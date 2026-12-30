import Foundation
import Testing
@testable import Daemonscope

private let userPlist = "/Users/me/Library/LaunchAgents/com.example.agent.plist"

private func disk(
    _ label: String? = "com.example.agent", path: String = userPlist, location: JobLocation = .userAgents,
    program: String? = "/usr/local/bin/agent", owningApp: String? = nil
) -> DiskJob {
    DiskJob(
        path: path, location: location, owningApp: owningApp, label: label, program: program, bundleProgram: nil,
        programArguments: [], runAtLoad: nil, disabledInPlist: nil, keepAlive: nil, startInterval: nil,
        environmentVariables: [:])
}

private func loaded(
    _ label: String = "com.example.agent", domain: String = "gui/501", path: String? = userPlist,
    program: String? = "/usr/local/bin/agent", pid: Int? = 42
) -> LoadedJob {
    LoadedJob(
        domain: domain, label: label, path: path, submittedBy: nil, type: "LaunchAgent",
        state: pid == nil ? "not running" : "running", pid: pid, program: program, lastExit: nil, parentBundleID: nil)
}

private func entry(
    disk: DiskJob? = disk(), loaded: LoadedJob? = loaded(), state: JobState = .running, disabledOverride: Bool? = nil
) -> InventoryEntry {
    InventoryEntry(disk: disk, loaded: loaded, disabledOverride: disabledOverride, state: state)
}

private func readOnlyReason(_ entry: InventoryEntry) -> String? {
    if case .readOnly(let reason) = JobControl.eligibility(for: entry, uid: 501) { reason } else { nil }
}

/// Answers `print` from canned outputs and records every call to either closure.
private final class FakeLaunchctl: @unchecked Sendable {
    private let lock = NSLock()
    var printOutput: Result<String, Error>
    var actResult: Result<String, Error> = .success("")
    private(set) var queries: [[String]] = []
    private(set) var actions: [[String]] = []

    init(print: Result<String, Error>) { printOutput = print }

    func controller(plist: Result<PlistFile, Error> = .failure(CocoaError(.fileReadNoSuchFile))) -> JobController {
        JobController(
            uid: 501,
            query: { args, _ in
                self.lock.withLock { self.queries.append(args) }
                return try self.printOutput.get()
            },
            act: { args, _, _ in
                self.lock.withLock { self.actions.append(args) }
                return try self.actResult.get()
            },
            readPlist: { _, _ in try plist.get() })
    }
}

private let notFound = LaunchctlCollector.CollectError.exited(113, "Could not find service \"x\" in domain for user gui: 501")

private func printed(
    _ label: String = "com.example.agent", path: String = userPlist, program: String = "/usr/local/bin/agent"
) -> String {
    "gui/501/\(label) = {\n\tpath = \(path)\n\ttype = LaunchAgent\n\tstate = running\n\tprogram = \(program)\n}\n"
}

struct JobControlEligibilityTests {
    @Test func actionsFollowTheJobsState() {
        let cases: [(InventoryEntry, [JobAction])] = [
            (entry(state: .running), [.stop, .restart, .unload, .disable]),
            (entry(loaded: loaded(pid: nil), state: .loadedNotRunning), [.start, .unload, .disable]),
            (entry(state: .running, disabledOverride: true), [.stop, .restart, .unload, .enable]),
            (entry(loaded: nil, state: .foundOnDisk), [.load, .disable]),
            (entry(loaded: nil, state: .disabled, disabledOverride: true), [.enable]),
        ]
        for (entry, expected) in cases {
            #expect(JobControl.eligibility(for: entry, uid: 501).actions == expected, "\(entry.state)")
        }
    }

    @Test func globalAgentsAreManageableInTheUsersOwnDomains() {
        let job = disk(path: "/Library/LaunchAgents/com.example.agent.plist", location: .globalAgents)
        let inGui = entry(disk: job, loaded: loaded(path: job.path))
        let inUser = entry(disk: job, loaded: loaded(domain: "user/501", path: job.path))
        guard case .manageable(let target, _) = JobControl.eligibility(for: inGui, uid: 501),
              case .manageable(let userTarget, _) = JobControl.eligibility(for: inUser, uid: 501)
        else { Issue.record("expected both to be manageable"); return }
        #expect(target.serviceTarget == "gui/501/com.example.agent")
        #expect(userTarget.serviceTarget == "user/501/com.example.agent")
    }

    @Test func anUnloadedAgentTargetsTheGuiDomain() throws {
        guard case .manageable(let target, _) = JobControl.eligibility(for: entry(loaded: nil, state: .foundOnDisk), uid: 501)
        else { Issue.record("expected manageable"); return }
        #expect(target.domain == "gui/501")
    }

    @Test func onlyAgentLocationsAreManageable() {
        let readOnly: [(JobLocation, String, String?)] = [
            (.globalDaemons, "/Library/LaunchDaemons/a.plist", nil),
            (.appDaemons, "/Applications/A.app/Contents/Library/LaunchDaemons/a.plist", "/Applications/A.app"),
            (.appAgents, "/Applications/A.app/Contents/Library/LaunchAgents/a.plist", "/Applications/A.app"),
            (.systemAgents, "/System/Library/LaunchAgents/a.plist", nil),
            (.systemDaemons, "/System/Library/LaunchDaemons/a.plist", nil),
        ]
        for (location, path, app) in readOnly {
            let job = disk(path: path, location: location, owningApp: app)
            #expect(readOnlyReason(entry(disk: job, loaded: loaded(path: path))) != nil, "\(location)")
        }
    }

    @Test func appleJobsAreReadOnlyByPathWhateverTheirLocation() {
        // Loaded from a SIP-protected plist, even though the matched disk record claims to be a user agent.
        let entry = entry(loaded: loaded(path: "/System/Library/LaunchAgents/com.apple.x.plist"))
        #expect(readOnlyReason(entry) == "Apple's jobs are read-only.")
    }

    @Test func doubtfulEvidenceMakesAJobReadOnly() {
        var tampered = loaded()
        tampered.detailsTampered = true
        var suspect = loaded()
        suspect.rowSuspect = true
        #expect(readOnlyReason(entry(state: .unknown)) != nil)
        #expect(readOnlyReason(entry(loaded: tampered)) == "launchd's output about this job looked forged.")
        #expect(readOnlyReason(entry(loaded: suspect)) == "launchd's output about this job looked forged.")
    }

    @Test func jobsWithoutAUsablePlistAreReadOnly() {
        #expect(readOnlyReason(entry(disk: nil)) != nil)
        #expect(readOnlyReason(entry(disk: disk(nil), loaded: nil, state: .foundOnDisk)) == "Its plist has no Label.")
        #expect(readOnlyReason(entry(disk: disk("evil\n\tjob"), loaded: nil, state: .foundOnDisk)) != nil)
    }

    @Test func aLoadedLabelThatDiffersFromThePlistIsReadOnly() {
        #expect(readOnlyReason(entry(loaded: loaded("com.example.other"))) != nil)
    }

    @Test func jobsOutsideTheUsersOwnDomainsAreReadOnly() {
        #expect(readOnlyReason(entry(loaded: loaded(domain: "system"))) != nil)
        #expect(readOnlyReason(entry(loaded: loaded(domain: "gui/502"))) != nil)
    }

    @Test func appInstancesAreReadOnly() {
        let job = LoadedJob(
            domain: "gui/501", label: "application.com.example.App.1.2", path: nil,
            submittedBy: "(submitted by runningboardd (pid 1))", type: nil, state: "running", pid: 1, program: nil,
            lastExit: nil, parentBundleID: nil)
        #expect(readOnlyReason(entry(loaded: job)) == "Per-app instances are managed by macOS.")
    }
}

struct JobControlArgumentTests {
    @Test func buildsOneArgvEntryPerPartAndKeepsTheLabelAfterTheDomain() throws {
        let job = disk("-h odd label", path: "/Users/me/Library/LaunchAgents/odd label.plist")
        guard case .manageable(let target, _) = JobControl.eligibility(
            for: entry(disk: job, loaded: loaded("-h odd label", path: job.path)), uid: 501)
        else { Issue.record("expected manageable"); return }
        let service = "gui/501/-h odd label"
        #expect(JobControl.arguments(for: .start, target: target) == ["kickstart", service])
        #expect(JobControl.arguments(for: .restart, target: target) == ["kickstart", "-k", service])
        #expect(JobControl.arguments(for: .stop, target: target) == ["kill", "SIGTERM", service])
        #expect(JobControl.arguments(for: .unload, target: target) == ["bootout", service])
        #expect(JobControl.arguments(for: .enable, target: target) == ["enable", service])
        #expect(JobControl.arguments(for: .disable, target: target) == ["disable", service])
        #expect(JobControl.arguments(for: .load, target: target)
            == ["bootstrap", "gui/501", "/Users/me/Library/LaunchAgents/odd label.plist"])
    }
}

struct JobControllerTests {
    @Test func confirmationAndVerificationUseTheLoadedProgram() throws {
        let job = entry(disk: disk(program: "/bin/replacement"))
        guard case .manageable(let target, _) = JobControl.eligibility(for: job, uid: 501) else {
            Issue.record("Expected a manageable loaded agent")
            return
        }
        let message = JobActionRequest(action: .stop, entry: job, target: target).message
        #expect(message.contains("Loaded program: /usr/local/bin/agent"))
        #expect(message.contains("Program on disk: /bin/replacement"))
        let changed = FakeLaunchctl(print: .success(printed(program: "/bin/replacement")))
        #expect(throws: JobControlError.self) { try changed.controller().perform(.stop, on: job) }
        #expect(changed.actions.isEmpty)
    }

    @Test func missingLoadedProgramIsNotInferredFromDisk() throws {
        let job = entry(loaded: loaded(program: nil))
        guard case .manageable(let target, _) = JobControl.eligibility(for: job, uid: 501) else {
            Issue.record("Expected a manageable loaded agent")
            return
        }
        let message = JobActionRequest(action: .stop, entry: job, target: target).message
        #expect(message.contains("Loaded program: Unknown"))
        #expect(message.contains("Program on disk: /usr/local/bin/agent"))
        let changed = FakeLaunchctl(print: .success(printed()))
        #expect(throws: JobControlError.self) { try changed.controller().perform(.stop, on: job) }
        #expect(changed.actions.isEmpty)
    }

    @Test func checksLaunchdThenActs() throws {
        let fake = FakeLaunchctl(print: .success(printed()))
        try fake.controller().perform(.stop, on: entry())
        #expect(fake.queries == [["print", "gui/501/com.example.agent"]])
        #expect(fake.actions == [["kill", "SIGTERM", "gui/501/com.example.agent"]])
    }

    @Test func refusesWhenLaunchdReportsADifferentPlistOrProgram() {
        for output in [printed(path: "/tmp/swapped.plist"), printed(program: "/tmp/payload")] {
            let fake = FakeLaunchctl(print: .success(output))
            #expect(throws: JobControlError.self) { try fake.controller().perform(.restart, on: entry()) }
            #expect(fake.actions.isEmpty)
        }
    }

    @Test func refusesWhenTheLoadedStateChanged() {
        let gone = FakeLaunchctl(print: .failure(notFound))
        #expect(throws: JobControlError.changedSinceRefresh("The job is no longer loaded.")) {
            try gone.controller().perform(.unload, on: entry())
        }
        let appeared = FakeLaunchctl(print: .success(printed()))
        #expect(throws: JobControlError.changedSinceRefresh("The job has been loaded since the last refresh.")) {
            try appeared.controller().perform(.disable, on: entry(loaded: nil, state: .foundOnDisk))
        }
        #expect(gone.actions.isEmpty && appeared.actions.isEmpty)
    }

    @Test func refusesWhenLaunchdsAnswerCantBeTrusted() {
        // A second block in a per-job print means the job is forging output.
        let fake = FakeLaunchctl(print: .success(printed() + printed()))
        #expect(throws: JobControlError.unverifiable) { try fake.controller().perform(.stop, on: entry()) }
        #expect(fake.actions.isEmpty)
    }

    @Test func refusesActionsTheStateDoesntAllow() {
        let fake = FakeLaunchctl(print: .success(printed()))
        #expect(throws: JobControlError.actionUnavailable(.load)) { try fake.controller().perform(.load, on: entry()) }
        #expect(fake.queries.isEmpty && fake.actions.isEmpty)
    }

    @Test func refusesReadOnlyJobsWithoutAskingLaunchd() {
        let fake = FakeLaunchctl(print: .success(printed()))
        #expect(throws: JobControlError.notManageable("Its state is unknown, so it can't be managed safely.")) {
            try fake.controller().perform(.stop, on: entry(state: .unknown))
        }
        #expect(fake.queries.isEmpty && fake.actions.isEmpty)
    }

    @Test func loadsOnlyTheUnchangedPlistFromATrustedFile() throws {
        let unloaded = entry(loaded: nil, state: .foundOnDisk)
        let shown = disk()
        let ok = FakeLaunchctl(print: .failure(notFound))
        try ok.controller(plist: .success(PlistFile(job: shown, ownerIDs: [501, 501], isWritableByOthers: false)))
            .perform(.load, on: unloaded)
        #expect(ok.actions == [["bootstrap", "gui/501", userPlist]])

        let rootOwned = FakeLaunchctl(print: .failure(notFound))
        try rootOwned.controller(plist: .success(PlistFile(job: shown, ownerIDs: [0, 0], isWritableByOthers: false)))
            .perform(.load, on: unloaded)
        #expect(rootOwned.actions.count == 1)

        let refused: [PlistFile] = [
            PlistFile(job: disk(program: "/tmp/payload"), ownerIDs: [501, 501], isWritableByOthers: false),
            PlistFile(job: shown, ownerIDs: [501, 502], isWritableByOthers: false),
            PlistFile(job: shown, ownerIDs: [501, 501], isWritableByOthers: true),
        ]
        for file in refused {
            let fake = FakeLaunchctl(print: .failure(notFound))
            #expect(throws: JobControlError.self) {
                try fake.controller(plist: .success(file)).perform(.load, on: unloaded)
            }
            #expect(fake.actions.isEmpty)
        }

        let unreadable = FakeLaunchctl(print: .failure(notFound))
        #expect(throws: JobControlError.self) { try unreadable.controller().perform(.load, on: unloaded) }
        #expect(unreadable.actions.isEmpty)
    }

    @Test func reportsLaunchctlFailuresAndTimeouts() {
        let failing = FakeLaunchctl(print: .success(printed()))
        failing.actResult = .failure(LaunchctlCollector.CollectError.exited(3, "No process to signal."))
        #expect(throws: JobControlError.failed(3, "No process to signal.")) {
            try failing.controller().perform(.stop, on: entry())
        }
        let slow = FakeLaunchctl(print: .success(printed()))
        slow.actResult = .failure(LaunchctlCollector.CollectError.timedOut)
        #expect(throws: JobControlError.timedOut) { try slow.controller().perform(.unload, on: entry()) }
    }
}

struct JobActionRunnerTests {
    @Test func returnsOutputAndReportsExitStatus() throws {
        #expect(try JobController.runAction(executable: "/bin/echo", arguments: ["hi"], timeout: .seconds(5)) == "hi\n")
        #expect(throws: LaunchctlCollector.CollectError.exited(1, "")) {
            try JobController.runAction(executable: "/usr/bin/false", arguments: [], timeout: .seconds(5))
        }
    }

    @Test func reportsLateNonzeroExitWithStderr() throws {
        let completion = ActionCompletion()
        #expect(throws: LaunchctlCollector.CollectError.timedOut) {
            try JobController.runAction(
                executable: "/bin/sh", arguments: ["-c", "sleep 0.3; echo refused >&2; exit 7"],
                timeout: .milliseconds(50), completion: completion)
        }
        try #require(completion.group.wait(timeout: .now() + 5) == .success)
        #expect(completion.failure == .failed(7, "refused"))
    }

    @Test func stopsWaitingAtTheDeadlineWithoutKillingTheCommand() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("daemonscope-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let completion = ActionCompletion()
        let start = ContinuousClock.now
        #expect(throws: LaunchctlCollector.CollectError.timedOut) {
            try JobController.runAction(
                executable: "/bin/sh", arguments: ["-c", "sleep 0.5; touch \"$0\"", marker.path], timeout: .milliseconds(100),
                completion: completion)
        }
        #expect(ContinuousClock.now - start < .milliseconds(450))
        #expect(completion.group.wait(timeout: .now()) == .timedOut)
        #expect(completion.group.wait(timeout: .now() + 5) == .success)
        // Left running, the command finishes its work.
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func readsAPlistWithItsOwnershipAndPermissions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("daemonscope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.plist")
        let plist: [String: Any] = ["Label": "com.example.a", "Program": "/bin/sleep"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: file)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let read = try JobController.readPlistFile(path: file.path, location: .userAgents)
        #expect(read.job.label == "com.example.a")
        #expect(read.ownerIDs == [getuid(), getuid()])
        #expect(!read.isWritableByOthers)

        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        #expect(try JobController.readPlistFile(path: file.path, location: .userAgents).isWritableByOthers)

        let link = dir.appendingPathComponent("link.plist")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(try JobController.readPlistFile(path: link.path, location: .userAgents).job.symlinkTarget != nil)
    }
}

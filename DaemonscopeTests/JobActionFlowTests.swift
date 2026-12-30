import Foundation
import Testing
@testable import Daemonscope

/// Counts collections and records the action calls a store's controller makes.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _collections = 0
    private var _actions: [[String]] = []
    var actResult: Result<String, Error> = .success("")
    /// Held until released, so a test can keep an action running.
    let actGate = DispatchSemaphore(value: 0)
    var holdsActions = false
    var simulateTimeout = false
    var lateFailure: JobControlError?
    let refreshGate = DispatchSemaphore(value: 0)
    var holdSecondCollection = false
    var failingCollection: Int?
    /// Queries that get no answer in the third collection, the first one after a timed-out action exits.
    var failedQueriesAfterExit: Set<String> = []

    var collections: Int { lock.withLock { _collections } }
    var actions: [[String]] { lock.withLock { _actions } }

    func collector(_ snapshot: LoadedSnapshot) -> LaunchctlCollector {
        LaunchctlCollector { [self] in
            let count = lock.withLock {
                _collections += 1
                return _collections
            }
            if holdSecondCollection && count == 2 { refreshGate.wait() }
            if count == failingCollection { throw LaunchctlCollector.CollectError.timedOut }
            if count == 3, !failedQueriesAfterExit.isEmpty {
                return LoadedSnapshot(jobs: snapshot.jobs, disabled: snapshot.disabled, failedQueries: failedQueriesAfterExit)
            }
            return snapshot
        }
    }

    func controller(printing output: String) -> JobController {
        JobController(
            uid: 501,
            query: { _, _ in output },
            act: { [self] args, _, completion in
                if simulateTimeout {
                    completion.group.enter()
                    DispatchQueue.global().async { [self] in
                        actGate.wait()
                        completion.finish(lateFailure)
                    }
                }
                lock.withLock { _actions.append(args) }
                if holdsActions { actGate.wait() }
                return try actResult.get()
            },
            readPlist: { _, _ in throw CocoaError(.fileReadNoSuchFile) })
    }
}

@MainActor
struct JobActionFlowTests {
    private let label = "com.example.a"

    /// A user agents folder holding one plist, with paths resolved the way discovery reports them.
    private func fixture() throws -> (folder: URL, plist: String) {
        let unresolved = FileManager.default.temporaryDirectory
            .appendingPathComponent("daemonscope-actions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: unresolved, withIntermediateDirectories: true)
        guard let resolved = realpath(unresolved.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(resolved) }
        let folder = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let plist = folder.appendingPathComponent("\(label).plist")
        try PropertyListSerialization.data(fromPropertyList: ["Label": label], format: .xml, options: 0).write(to: plist)
        return (folder, plist.path)
    }

    private func store(folder: URL, plist: String, recorder: Recorder) -> InventoryStore {
        let snapshot = LoadedSnapshot(
            jobs: [LoadedJob(domain: "gui/501", label: label, path: plist, submittedBy: nil, type: nil,
                             state: "running", pid: 7, program: nil, lastExit: nil, parentBundleID: nil)],
            disabled: [:])
        return InventoryStore(
            discovery: PlistDiscovery(jobDirectories: [.init(url: folder, location: .userAgents)], appSearchRoots: []),
            collector: recorder.collector(snapshot),
            controller: recorder.controller(printing: "gui/501/\(label) = {\n\tpath = \(plist)\n\tstate = running\n}\n"),
            uid: 501, refreshInterval: nil)
    }

    @Test func performRunsTheActionAndRefreshes() async throws {
        let (folder, plist) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = Recorder()
        let store = store(folder: folder, plist: plist, recorder: recorder)
        await store.refresh()
        let entry = try #require(store.entries.first)

        try await store.perform(.stop, on: entry)

        #expect(recorder.actions == [["kill", "SIGTERM", "gui/501/\(label)"]])
        #expect(recorder.collections == 2)
        #expect(store.actionInProgress == nil)
    }

    @Test func aFailedActionThrowsAndStillRefreshes() async throws {
        let (folder, plist) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = Recorder()
        recorder.actResult = .failure(LaunchctlCollector.CollectError.exited(3, "No process to signal."))
        let store = store(folder: folder, plist: plist, recorder: recorder)
        await store.refresh()
        let entry = try #require(store.entries.first)

        await #expect(throws: JobControlError.failed(3, "No process to signal.")) {
            try await store.perform(.stop, on: entry)
        }
        #expect(recorder.collections == 2)
        #expect(store.actionInProgress == nil)
    }

    @Test func failedPostExitRefreshKeepsActionsLockedUntilRetry() async throws {
        let (folder, plist) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = Recorder()
        recorder.simulateTimeout = true
        recorder.failingCollection = 3
        recorder.lateFailure = .failed(3, "No process to signal.")
        recorder.actResult = .failure(LaunchctlCollector.CollectError.timedOut)
        let store = store(folder: folder, plist: plist, recorder: recorder)
        await store.refresh()
        let entry = try #require(store.entries.first)
        await #expect(throws: JobControlError.timedOut) { try await store.perform(.stop, on: entry) }
        let deadline = ContinuousClock.now + .seconds(5)
        while (recorder.collections < 2 || store.isRefreshing), ContinuousClock.now < deadline { await Task.yield() }
        recorder.actGate.signal()
        while (recorder.collections < 3 || store.isRefreshing), ContinuousClock.now < deadline { await Task.yield() }
        #expect(store.loadedError != nil)
        #expect(store.lateActionMessage?.contains("No process to signal.") == true)
        #expect(store.actionStatus?.contains("Refresh") == true)
        #expect(store.actionState == .awaitingRefresh(entry.id, afterTimeout: true))
        await #expect(throws: JobControlError.notManageable("Another action is still running.")) {
            try await store.perform(.restart, on: entry)
        }
        #expect(recorder.actions.count == 1)
        await store.refresh()
        #expect(store.actionState == .idle)
        #expect(store.loadedError == nil)
        #expect(store.lateActionMessage?.contains("No process to signal.") == true)

        recorder.simulateTimeout = false
        recorder.actResult = .success("")
        try await store.perform(.stop, on: entry)
        #expect(recorder.actions.count == 2)
        #expect(store.lateActionMessage == nil)
    }

    /// Times out a Stop, lets it exit, and waits for the refresh that follows.
    private func stopAndExitLate(_ store: InventoryStore, _ entry: InventoryEntry, _ recorder: Recorder) async {
        await #expect(throws: JobControlError.timedOut) { try await store.perform(.stop, on: entry) }
        let deadline = ContinuousClock.now + .seconds(5)
        while (recorder.collections < 2 || store.isRefreshing), ContinuousClock.now < deadline { await Task.yield() }
        #expect(store.isActionUnderWay)
        recorder.actGate.signal()
        while (recorder.collections < 3 || store.isRefreshing), ContinuousClock.now < deadline { await Task.yield() }
        #expect(recorder.collections == 3)
    }

    @Test(arguments: ["gui/501", "dumpstate"])
    func partialPostExitRefreshKeepsActionsLockedUntilRetry(failedQuery: String) async throws {
        let (folder, plist) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = Recorder()
        recorder.simulateTimeout = true
        recorder.failedQueriesAfterExit = [failedQuery]
        recorder.actResult = .failure(LaunchctlCollector.CollectError.timedOut)
        let store = store(folder: folder, plist: plist, recorder: recorder)
        await store.refresh()
        let entry = try #require(store.entries.first)

        await stopAndExitLate(store, entry, recorder)
        #expect(store.loadedError == nil)
        #expect(store.actionState == .awaitingRefresh(entry.id, afterTimeout: true))
        #expect(store.actionStatus?.contains("Click Refresh") == true)
        #expect(!store.isActionUnderWay)

        await store.refresh()
        #expect(store.actionState == .idle)
    }

    @Test func failureInAnotherDomainDoesNotKeepActionsLocked() async throws {
        let (folder, plist) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = Recorder()
        recorder.simulateTimeout = true
        recorder.failedQueriesAfterExit = ["system"]
        recorder.actResult = .failure(LaunchctlCollector.CollectError.timedOut)
        let store = store(folder: folder, plist: plist, recorder: recorder)
        await store.refresh()
        let entry = try #require(store.entries.first)

        await stopAndExitLate(store, entry, recorder)
        #expect(store.actionState == .idle)
    }

    @Test func timeoutDuringRefreshQueuesAnotherScanBeforeExit() async throws {
        let (folder, plist) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = Recorder()
        recorder.simulateTimeout = true
        recorder.holdSecondCollection = true
        recorder.actResult = .failure(LaunchctlCollector.CollectError.timedOut)
        let store = store(folder: folder, plist: plist, recorder: recorder)
        await store.refresh()
        let entry = try #require(store.entries.first)

        let refresh = Task { await store.refresh() }
        let deadline = ContinuousClock.now + .seconds(5)
        while recorder.collections < 2, ContinuousClock.now < deadline { await Task.yield() }
        #expect(recorder.collections == 2)
        await #expect(throws: JobControlError.timedOut) { try await store.perform(.stop, on: entry) }
        recorder.refreshGate.signal()
        await refresh.value
        #expect(recorder.collections == 3)
        #expect(store.actionState == .timedOut(entry.id))

        recorder.actGate.signal()
        while store.actionInProgress != nil, ContinuousClock.now < deadline { await Task.yield() }
        #expect(store.actionState == .idle)
        #expect(recorder.collections == 4)
        #expect(store.lateActionMessage?.contains("completed") == true)
    }

    @Test func timeoutKeepsActionsLockedUntilExitAndRefresh() async throws {
        let (folder, plist) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = Recorder()
        recorder.simulateTimeout = true
        recorder.holdSecondCollection = true
        recorder.actResult = .failure(LaunchctlCollector.CollectError.timedOut)
        let store = store(folder: folder, plist: plist, recorder: recorder)
        await store.refresh()
        let entry = try #require(store.entries.first)
        await #expect(throws: JobControlError.timedOut) { try await store.perform(.stop, on: entry) }
        #expect(store.actionInProgress == entry.id)
        await #expect(throws: JobControlError.notManageable("Another action is still running.")) {
            try await store.perform(.restart, on: entry)
        }
        #expect(recorder.actions.count == 1)
        #expect(store.actionState == .timedOut(entry.id))
        #expect(store.actionStatus?.contains("launchctl") == true)
        // The timeout refresh is still collecting a snapshot when the action exits.
        let deadline = ContinuousClock.now + .seconds(5)
        while recorder.collections < 2, ContinuousClock.now < deadline { await Task.yield() }
        #expect(recorder.collections == 2)
        recorder.actGate.signal()
        while store.actionState == .timedOut(entry.id), ContinuousClock.now < deadline { await Task.yield() }
        #expect(store.actionState == .awaitingRefresh(entry.id, afterTimeout: true))
        #expect(store.actionInProgress == entry.id)
        recorder.refreshGate.signal()
        while store.actionInProgress != nil, ContinuousClock.now < deadline { await Task.yield() }
        #expect(store.actionState == .idle)
        #expect(recorder.collections == 3)
    }

    @Test func onlyOneActionRunsAtATime() async throws {
        let (folder, plist) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = Recorder()
        recorder.holdsActions = true
        let store = store(folder: folder, plist: plist, recorder: recorder)
        await store.refresh()
        let entry = try #require(store.entries.first)

        let first = Task { try await store.perform(.stop, on: entry) }
        while store.actionInProgress == nil { await Task.yield() }
        #expect(store.actionInProgress == entry.id)
        await #expect(throws: JobControlError.self) { try await store.perform(.restart, on: entry) }

        recorder.actGate.signal()
        try await first.value
        #expect(recorder.actions.count == 1)
    }
}

struct JobActionMessageTests {
    private func target(keepAlive: DiskJob.KeepAlive? = nil, runAtLoad: Bool? = nil, loaded: Bool = true) -> JobTarget {
        let disk = DiskJob(
            path: "/Users/me/Library/LaunchAgents/a.plist", location: .userAgents, owningApp: nil, label: "com.example.a",
            program: "/usr/local/bin/a", bundleProgram: nil, programArguments: [], runAtLoad: runAtLoad,
            disabledInPlist: nil, keepAlive: keepAlive, startInterval: nil, environmentVariables: [:])
        let job = LoadedJob(
            domain: "gui/501", label: "com.example.a", path: disk.path, submittedBy: nil, type: nil, state: "running",
            pid: 1, program: disk.executablePath, lastExit: nil, parentBundleID: nil)
        return JobTarget(domain: "gui/501", label: "com.example.a", disk: disk, loaded: loaded ? job : nil)
    }

    @Test func persistentActionsSayTheyPersist() {
        #expect(JobAction.disable.consequence(for: target()).contains("persists across reboots"))
        #expect(JobAction.enable.consequence(for: target()).contains("persists across reboots"))
        #expect(JobAction.disable.consequence(for: target()).contains("stays loaded until you unload it"))
        #expect(!JobAction.disable.consequence(for: target(loaded: false)).contains("stays loaded"))
    }

    @Test func stopWarnsWhenKeepAliveWillRestartTheJob() {
        #expect(JobAction.stop.consequence(for: target(keepAlive: .always(true))).contains("KeepAlive"))
        #expect(JobAction.stop.consequence(for: target(keepAlive: .conditional(["SuccessfulExit"]))).contains("KeepAlive"))
        #expect(!JobAction.stop.consequence(for: target(keepAlive: .always(false))).contains("KeepAlive"))
        #expect(!JobAction.stop.consequence(for: target()).contains("KeepAlive"))
    }

    @Test func stopSaysHowToKeepAKeepAliveJobStopped() {
        #expect(JobAction.stop.consequence(for: target(keepAlive: .always(true))).contains("Unload it to keep it stopped"))
    }

    @Test func stopDistinguishesDiskSettingsFromLoadedSettings() {
        #expect(JobAction.stop.consequence(for: target(keepAlive: .always(true))).contains("on disk"))
        #expect(JobAction.stop.consequence(for: target()).contains("older settings"))
    }

    @Test func loadMentionsRunAtLoad() {
        #expect(JobAction.load.consequence(for: target(runAtLoad: true, loaded: false)).contains("RunAtLoad"))
        #expect(!JobAction.load.consequence(for: target(loaded: false)).contains("RunAtLoad"))
    }

    @Test func onlyActionsThatStopSomethingAreDestructive() {
        #expect(JobAction.allCases.filter(\.isDestructive) == [.stop, .unload, .disable])
    }

    @Test func confirmationNamesTheLabelPlistAndProgram() {
        let message = JobActionRequest(action: .unload, entry: InventoryEntry(
            disk: nil, loaded: nil, disabledOverride: nil, state: .running), target: target()).message
        #expect(message.contains("Label: com.example.a"))
        #expect(message.contains("Plist: /Users/me/Library/LaunchAgents/a.plist"))
        #expect(message.contains("Program: /usr/local/bin/a"))
    }
}

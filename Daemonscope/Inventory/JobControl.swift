import Foundation

/// Something Daemonscope can ask launchd to do to an agent.
enum JobAction: String, CaseIterable, Sendable {
    case start
    case restart
    case stop
    case load
    case unload
    case enable
    case disable

    var displayName: String {
        switch self {
        case .start: "Start"
        case .restart: "Restart"
        case .stop: "Stop"
        case .load: "Load"
        case .unload: "Unload"
        case .enable: "Enable"
        case .disable: "Disable"
        }
    }
}

/// The job an action is aimed at, with the evidence it was chosen on. The controller checks that evidence
/// against launchd and the plist again right before acting.
struct JobTarget: Sendable, Hashable {
    let domain: String
    let label: String
    /// The plist as read at the last refresh, which is what the user saw and confirmed.
    let disk: DiskJob
    /// What launchd reported at the last refresh; `nil` when the job wasn't loaded.
    let loaded: LoadedJob?

    var serviceTarget: String { "\(domain)/\(label)" }
}

enum JobEligibility: Equatable, Sendable {
    case manageable(JobTarget, actions: [JobAction])
    case readOnly(reason: String)

    var actions: [JobAction] {
        if case .manageable(_, let actions) = self { actions } else { [] }
    }
}

enum JobControlError: Error, Equatable, LocalizedError {
    case notManageable(String)
    case actionUnavailable(JobAction)
    /// launchd or the plist no longer matches what the last refresh showed.
    case changedSinceRefresh(String)
    /// launchd's answer about the job couldn't be read or trusted.
    case unverifiable
    case launchFailed(String)
    case failed(Int32, String)
    /// launchctl was still running at the deadline. It's left running, so the action may still take effect.
    case timedOut

    var errorDescription: String? {
        switch self {
        case .notManageable(let reason): reason
        case .actionUnavailable(let action): "\(action.displayName) isn't available for this job in its current state."
        case .changedSinceRefresh(let what): "\(what) Refresh and try again."
        case .unverifiable: "launchd's answer about this job couldn't be confirmed, so nothing was done."
        case .launchFailed(let reason): "Couldn't run launchctl: \(reason)"
        case .failed(let code, let message):
            "launchctl exited with status \(code)" + (message.isEmpty ? "." : ": \(message)")
        case .timedOut: "launchctl didn't finish in time. The result is unknown; refresh to see the job's state."
        }
    }
}

/// Decides which jobs may be managed and builds the launchctl commands.
///
/// Only agents from `~/Library/LaunchAgents` and `/Library/LaunchAgents`, loaded (or loadable) in the user's
/// own `gui` or `user` domain, are manageable: those need no admin rights. Daemons need root, app-bundled
/// agents are re-registered by their app, and Apple's jobs are guarded by SIP. Any doubt about the evidence
/// (unknown state, forged-looking launchd output) makes a job read-only.
enum JobControl {
    static func eligibility(for entry: InventoryEntry, uid: uid_t) -> JobEligibility {
        if entry.isApple { return .readOnly(reason: "Apple's jobs are read-only.") }
        if entry.isAppInstance { return .readOnly(reason: "Per-app instances are managed by macOS.") }
        guard let disk = entry.disk else {
            return .readOnly(reason: "Only jobs with a plist on disk can be managed.")
        }
        switch disk.location {
        case .userAgents, .globalAgents:
            break
        case .appAgents:
            return .readOnly(reason: "Managed by its app. Use System Settings → General → Login Items.")
        case .globalDaemons, .appDaemons, .systemDaemons:
            return .readOnly(reason: "Daemons run as root, so Daemonscope can't manage them.")
        case .systemAgents:
            return .readOnly(reason: "Apple's jobs are read-only.")
        }
        guard entry.state != .unknown else {
            return .readOnly(reason: "Its state is unknown, so it can't be managed safely.")
        }
        if let loaded = entry.loaded, loaded.detailsTampered || loaded.rowSuspect {
            return .readOnly(reason: "launchd's output about this job looked forged.")
        }
        guard let label = disk.label else { return .readOnly(reason: "Its plist has no Label.") }
        guard isPassable(label) else { return .readOnly(reason: "Its label contains control characters.") }

        let ownDomains = ["gui/\(uid)", "user/\(uid)"]
        let domain: String
        if let loaded = entry.loaded {
            guard ownDomains.contains(loaded.domain) else {
                return .readOnly(reason: "It's loaded in \(loaded.domain), outside your own session.")
            }
            guard loaded.label == label else {
                return .readOnly(reason: "Its plist's label no longer matches the loaded job.")
            }
            domain = loaded.domain
        } else {
            domain = ownDomains[0]
        }

        let toggle: JobAction = entry.disabledOverride == true ? .enable : .disable
        let actions: [JobAction] =
            switch entry.state {
            case .running: [.stop, .restart, .unload, toggle]
            case .loadedNotRunning: [.start, .unload, toggle]
            // launchd refuses to load a disabled job, so enabling comes first.
            case .disabled: [.enable]
            case .foundOnDisk: [.load, .disable]
            case .unknown: []
            }
        return .manageable(JobTarget(domain: domain, label: label, disk: disk, loaded: entry.loaded), actions: actions)
    }

    /// Arguments for `/bin/launchctl`. Each is passed as its own argv entry, never through a shell, and the
    /// label always follows `<domain>/`, so it can't be read as an option.
    static func arguments(for action: JobAction, target: JobTarget) -> [String] {
        switch action {
        case .start: ["kickstart", target.serviceTarget]
        case .restart: ["kickstart", "-k", target.serviceTarget]
        case .stop: ["kill", "SIGTERM", target.serviceTarget]
        case .load: ["bootstrap", target.domain, target.disk.path]
        case .unload: ["bootout", target.serviceTarget]
        case .enable: ["enable", target.serviceTarget]
        case .disable: ["disable", target.serviceTarget]
        }
    }

    /// A label with control characters can't be passed back to launchctl safely and is forged anyway.
    static func isPassable(_ label: String) -> Bool {
        !label.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

/// A plist file as it is right now, for the check before loading it.
struct PlistFile: Sendable {
    let job: DiskJob
    /// Owners of the path and, for a symlink, of the file it resolves to.
    let ownerIDs: [uid_t]
    /// The resolved file can be written by its group or by anyone.
    let isWritableByOthers: Bool
}

/// Runs job actions, after confirming that launchd and the plist still match what the user was shown.
struct JobController: Sendable {
    typealias Launchctl = @Sendable ([String], Duration) throws -> String

    static let queryTimeout: Duration = .seconds(10)
    /// `bootout` waits for the job to exit, up to its `ExitTimeOut` (20 s by default).
    static let actionTimeout: Duration = .seconds(60)

    let uid: uid_t
    /// Read-only launchctl calls (`print`).
    let query: Launchctl
    /// launchctl calls that change state. Must not kill launchctl on timeout.
    let act: Launchctl
    let readPlist: @Sendable (String, JobLocation) throws -> PlistFile

    static let live = JobController(
        uid: getuid(),
        query: { try LaunchctlCollector.run(executable: "/bin/launchctl", arguments: $0, timeout: $1) },
        act: { try JobController.runAction(executable: "/bin/launchctl", arguments: $0, timeout: $1) },
        readPlist: JobController.readPlistFile)

    /// Checks `entry` again and runs `action`. Blocks, so call it off the main actor.
    func perform(_ action: JobAction, on entry: InventoryEntry) throws {
        let target: JobTarget
        switch JobControl.eligibility(for: entry, uid: uid) {
        case .readOnly(let reason):
            throw JobControlError.notManageable(reason)
        case .manageable(let manageable, let actions):
            guard actions.contains(action) else { throw JobControlError.actionUnavailable(action) }
            target = manageable
        }

        try verifyLaunchd(target)
        if action == .load { try verifyPlist(target) }

        do {
            _ = try act(JobControl.arguments(for: action, target: target), Self.actionTimeout)
        } catch let error as JobControlError {
            throw error
        } catch LaunchctlCollector.CollectError.exited(let code, let message) {
            throw JobControlError.failed(code, message)
        } catch LaunchctlCollector.CollectError.timedOut {
            throw JobControlError.timedOut
        } catch {
            throw JobControlError.launchFailed(error.localizedDescription)
        }
    }

    /// The job must still be loaded from the same plist with the same program, or still be absent.
    private func verifyLaunchd(_ target: JobTarget) throws {
        let lookup = SuspectJobVerifier.lookup(domain: target.domain, label: target.label) {
            try query($0, Self.queryTimeout)
        }
        switch (lookup, target.loaded) {
        case (.failed, _):
            throw JobControlError.unverifiable
        case (.notFound, nil):
            return
        case (.notFound, .some):
            throw JobControlError.changedSinceRefresh("The job is no longer loaded.")
        case (.found, nil):
            throw JobControlError.changedSinceRefresh("The job has been loaded since the last refresh.")
        case (.found(let fields), .some(let loaded)):
            guard fields["path"] == loaded.path else {
                throw JobControlError.changedSinceRefresh("launchd now reports a different plist for this job.")
            }
            if let program = loaded.program, fields["program"] != program {
                throw JobControlError.changedSinceRefresh("launchd now reports a different program for this job.")
            }
        }
    }

    /// What gets loaded must be exactly what the user was shown, in a file only they or root can change.
    private func verifyPlist(_ target: JobTarget) throws {
        let file: PlistFile
        do {
            file = try readPlist(target.disk.path, target.disk.location)
        } catch {
            throw JobControlError.changedSinceRefresh("Its plist can't be read any more.")
        }
        guard file.job == target.disk else {
            throw JobControlError.changedSinceRefresh("Its plist has changed.")
        }
        guard file.ownerIDs.allSatisfy({ $0 == uid || $0 == 0 }), !file.isWritableByOthers else {
            throw JobControlError.notManageable("Its plist can be changed by other users, so it won't be loaded.")
        }
    }

    static func readPlistFile(path: String, location: JobLocation) throws -> PlistFile {
        var link = stat()
        var resolved = stat()
        guard lstat(path, &link) == 0, stat(path, &resolved) == 0, (resolved.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let url = URL(fileURLWithPath: path)
        var job = try DiskJob.parse(data: try Data(contentsOf: url), path: path, location: location)
        job.symlinkTarget = PlistDiscovery.symlinkTarget(of: url)
        return PlistFile(
            job: job,
            ownerIDs: [link.st_uid, resolved.st_uid],
            isWritableByOthers: resolved.st_mode & (S_IWGRP | S_IWOTH) != 0)
    }

    /// Runs a state-changing command. Unlike `LaunchctlCollector.run`, it never kills the command: stopping
    /// `bootstrap` or `bootout` halfway could leave the job in a state nobody asked for. At the deadline it
    /// stops waiting and throws `timedOut`; the command keeps running and its output is discarded.
    static func runAction(executable: String, arguments: [String], timeout: Duration) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        do {
            try process.run()
        } catch {
            throw LaunchctlCollector.CollectError.launchFailed(error.localizedDescription)
        }

        let output = OutputBox()
        let readers = DispatchGroup()
        DispatchQueue.global().async(group: readers) { output.out = stdout.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: readers) { output.err = stderr.fileHandleForReading.readDataToEndOfFile() }

        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        guard exited.wait(timeout: .now() + seconds) == .success else {
            throw LaunchctlCollector.CollectError.timedOut
        }
        readers.wait()

        guard process.terminationStatus == 0 else {
            let message = String(decoding: output.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw LaunchctlCollector.CollectError.exited(process.terminationStatus, String(message.prefix(200)))
        }
        return String(decoding: output.out, as: UTF8.self)
    }

    /// Written by one reader each, and read only after `readers.wait()`.
    private final class OutputBox: @unchecked Sendable {
        var out = Data()
        var err = Data()
    }
}

extension JobAction {
    /// Stops something or keeps it from running, so the confirmation shows it as destructive.
    var isDestructive: Bool { self == .stop || self == .unload || self == .disable }

    /// What the action will do, for the confirmation dialog. States plainly what persists and what launchd
    /// may undo on its own.
    func consequence(for target: JobTarget) -> String {
        let keepsAlive = if case .always(false) = target.disk.keepAlive { false } else { target.disk.keepAlive != nil }
        switch self {
        case .start:
            return "Starts the job now."
        case .restart:
            return "Stops the running process and starts it again."
        case .stop:
            return keepsAlive
                ? "Sends SIGTERM to the running process. The job has KeepAlive, so launchd will probably start it again. Unload or disable it to keep it stopped."
                : "Sends SIGTERM to the running process. The job stays loaded and can start again on demand."
        case .load:
            return "Loads the job into \(target.domain) until you log out."
                + (target.disk.runAtLoad == true ? " It has RunAtLoad, so it starts right away." : "")
        case .unload:
            return "Stops the job if it's running and removes it from launchd. It's loaded again at your next login unless you disable it."
        case .enable:
            return "Lets launchd load this job again. This setting persists across reboots."
        case .disable:
            return "Stops launchd from loading this job, including at login. This setting persists across reboots."
                + (target.loaded != nil ? " The job is loaded now and stays loaded until you unload it." : "")
        }
    }
}

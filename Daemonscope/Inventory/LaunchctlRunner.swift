import Foundation

/// Blocking subprocess I/O shared by launchctl queries and actions.
enum LaunchctlRunner {
    enum TimeoutPolicy {
        case terminateQuery
        /// The caller supplies a fresh group to observe eventual exit even after the deadline.
        case trackAction(DispatchGroup)
    }

    static func run(executable: String, arguments: [String], timeout: Duration, policy: TimeoutPolicy) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
        let exited: DispatchGroup
        switch policy {
        case .terminateQuery: exited = DispatchGroup()
        case .trackAction(let completion): exited = completion
        }
        // Install the handler before launch so even a fast exit is observed. waitUntilExit polls
        // the run loop, which adds up when checking a suspect domain job by job.
        exited.enter()
        process.terminationHandler = { _ in exited.leave() }

        do {
            try process.run()
        } catch {
            exited.leave()
            throw LaunchctlCollector.CollectError.launchFailed(error.localizedDescription)
        }

        // Drain both pipes concurrently. dumpstate alone can exceed the pipe buffer by megabytes.
        let output = OutputBox()
        let readers = DispatchGroup()
        DispatchQueue.global().async(group: readers) { output.out = stdout.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: readers) { output.err = stderr.fileHandleForReading.readDataToEndOfFile() }

        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        guard exited.wait(timeout: .now() + seconds) == .success else {
            // Queries have no state to save. Never interrupt bootstrap or bootout mid-operation.
            if case .terminateQuery = policy, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                exited.wait()
            }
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

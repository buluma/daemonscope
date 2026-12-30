import Foundation

/// One writer records the late result before leaving the group. Read it only after wait or notify.
final class ActionCompletion: @unchecked Sendable {
    let group = DispatchGroup()
    private(set) var failure: JobControlError?

    func finish(_ error: JobControlError?) {
        failure = error
        group.leave()
    }
}

/// Blocking subprocess I/O shared by launchctl queries and actions.
enum LaunchctlRunner {
    enum TimeoutPolicy {
        case terminateQuery
        /// The caller supplies a fresh completion to observe eventual exit even after the deadline.
        case trackAction(ActionCompletion)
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
        let exited = DispatchGroup()
        // Install the handler before launch so even a fast exit is observed. waitUntilExit polls
        // the run loop and costs ~70 ms per call, which adds up when checking a suspect domain job by job.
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
            // Queries have no state to save, so SIGKILL enforces the deadline even if one ignores SIGTERM.
            // Never interrupt bootstrap or bootout mid-operation.
            switch policy {
            case .terminateQuery:
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    exited.wait()
                }
            case .trackAction(let completion):
                completion.group.enter()
                exited.notify(queue: .global()) {
                    readers.wait()
                    let code = process.terminationStatus
                    completion.finish(code == 0 ? nil : .failed(code, output.errorMessage))
                }
            }
            throw LaunchctlCollector.CollectError.timedOut
        }
        readers.wait()

        guard process.terminationStatus == 0 else {
            throw LaunchctlCollector.CollectError.exited(process.terminationStatus, output.errorMessage)
        }
        return String(decoding: output.out, as: UTF8.self)
    }

    /// Written by one reader each, and read only after `readers.wait()`.
    private final class OutputBox: @unchecked Sendable {
        var out = Data()
        var err = Data()

        var errorMessage: String {
            let message = String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return String(message.prefix(200))
        }
    }
}

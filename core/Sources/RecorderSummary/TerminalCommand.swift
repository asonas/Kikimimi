import Foundation

/// One short run of a terminal app's own command, `hc`, `herdr-app` or `rex`.
enum TerminalCommand {
    /// Runs to the end and returns what was written, which is small. A cancelled task ends the run.
    static func run(_ executable: URL, _ arguments: [String]) async throws -> (Int32, Data) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let box = ProcessBox(process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Int32, Data), any Error>) in
                process.terminationHandler = { ended in
                    let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
                    continuation.resume(returning: (ended.terminationStatus, data))
                }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            box.terminate()
        }
    }

    private final class ProcessBox: @unchecked Sendable {
        private let process: Process
        init(_ process: Process) { self.process = process }
        func terminate() { if process.isRunning { process.terminate() } }
    }
}

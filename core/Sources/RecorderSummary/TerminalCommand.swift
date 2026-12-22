import Foundation

/// One short run of a terminal app's own command, `hc`, `herdr-app` or `rex`.
enum TerminalCommand {
    /// They answer in well under a second. One that does not, such as when its server hangs, must not hold the chat up.
    static let limit = Duration.seconds(10)
    /// For what the app's quitting waits on, which has 10 s for all of it.
    static let endLimit = Duration.seconds(3)

    /// Runs to the end and returns what was written. Past `limit`, or when the task is cancelled, the run is ended and
    /// this throws.
    static func run(_ executable: URL, _ arguments: [String], limit: Duration = limit) async throws -> (Int32, Data) {
        let output = try await ChildProcess.run(
            executable: executable, arguments: arguments, environment: ProcessInfo.processInfo.environment,
            workingDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath), timeout: limit,
            outputLimit: 20_000_000)
        return (output.status, output.stdout)
    }
}

import Foundation
import RecorderCore

public enum HerdrLocator {
    /// Herdr's window command: the link its installer makes, then the app itself.
    public static func windowCandidates(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [home.appendingPathComponent(".local/bin/herdr-app"), URL(fileURLWithPath: "/Applications/Herdr.app/Contents/MacOS/Herdr")]
    }

    public static func findWindow(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                  isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> URL? {
        windowCandidates(home: home).first { isExecutable($0.path) }
    }

    /// The installer's own folder, then Homebrew's two prefixes.
    public static func candidates(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [home.appendingPathComponent(".local/bin/hc"),
         URL(fileURLWithPath: "/opt/homebrew/bin/hc"),
         URL(fileURLWithPath: "/usr/local/bin/hc")]
    }

    public static func find(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> URL? {
        candidates(home: home).first { isExecutable($0.path) }
    }
}

/// herdr-core through its command, `hc`. Each call is one short run of it; its output is JSON when piped.
public struct HerdrCLI: TerminalControl {
    public let app = TerminalApp.herdr

    public struct Failed: Error, Sendable, Equatable {
        public let arguments: [String]
        public let status: Int32
    }

    private let executable: URL
    /// Herdr's own command, `herdr-app`, which places terminals in its window. nil: terminals run without a pane.
    private let window: URL?
    private let limit: Duration

    public init(executable: URL, window: URL? = nil) { self.init(executable: executable, window: window, limit: TerminalCommand.limit) }

    init(executable: URL, window: URL? = nil, limit: Duration) { self.executable = executable; self.window = window; self.limit = limit }

    public func run(name: String, folder: URL, argv: [String]) async throws {
        try await call(["run", "--bg", "--no-parent", "--name", name, "--cwd", folder.path, "--"] + argv)
    }

    public func send(_ text: String, to name: String) async throws {
        // hc holds the text back while the person has an unfinished draft in the terminal
        try await call(["send", name, text], limit: limit * 6)
    }

    public func terminal(_ name: String) async throws -> TerminalState? {
        let (status, output) = try await TerminalCommand.run(executable, ["get", "--json", name], limit: limit)
        guard status == 0 else { return nil }
        return Self.terminal(from: output)
    }

    public func wait(for name: String, seconds: Int) async {
        _ = try? await TerminalCommand.run(executable, ["wait", name, "--timeout", String(seconds)], limit: .seconds(seconds) + limit)
    }

    public func press(_ keys: [String], in name: String) async throws { try await call(["keys", name] + keys) }

    public func screen(_ name: String) async -> String? {
        guard let (status, output) = try? await TerminalCommand.run(executable, ["read", name], limit: limit), status == 0 else { return nil }
        return String(decoding: output, as: UTF8.self)
    }

    public func show(_ name: String) async {
        // herdr-app knows a terminal by its address, not its name
        guard let window, let (status, output) = try? await TerminalCommand.run(executable, ["get", "--json", name], limit: limit), status == 0,
              let address = Self.address(from: output) else { return }
        // Herdr learns of a terminal hc has started about 0.4 s later (measured with hc 0.1.23); until then it says it
        // has none
        let keep = ["do", "terminal.keep", "--terminal", address, "--place", "tab"]
        for _ in 0..<20 {
            guard let (status, output) = try? await TerminalCommand.run(window, keep, limit: limit),
                  status != 0, String(decoding: output, as: UTF8.self).contains("no running terminal") else { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// Only on a click. Resolve the address again in case the terminal closed or the user already answered in Herdr.
    public func focusPendingChat() async -> Bool {
        guard let window, !Task.isCancelled,
              let (status, output) = try? await TerminalCommand.run(executable, ["get", "--json", TerminalChat.terminalName], limit: limit),
              status == 0, let arguments = Self.focusArguments(from: output), !Task.isCancelled,
              let (result, _) = try? await TerminalCommand.run(window, arguments, limit: limit) else { return false }
        return result == 0
    }

    static func focusArguments(from output: Data) -> [String]? {
        guard let terminal = terminal(from: output), terminal.isLive, terminal.status == "blocked",
              let address = address(from: output), !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return ["do", "agent.focus", "--terminal", address]
    }

    public func interrupt(_ name: String) async { _ = try? await TerminalCommand.run(executable, ["interrupt", name, "--timeout", "5"], limit: limit) }

    public func end(_ name: String) async {
        _ = try? await TerminalCommand.run(executable, ["kill", name], limit: min(limit, TerminalCommand.endLimit))
        _ = try? await TerminalCommand.run(executable, ["rm", name], limit: min(limit, TerminalCommand.endLimit))
    }

    static func address(from output: Data) -> String? {
        struct Reply: Decodable { let address: String }
        return (try? JSONDecoder().decode(Reply.self, from: output))?.address
    }

    /// nil when the output is not a terminal: an error object, or nothing.
    static func terminal(from output: Data) -> TerminalState? {
        struct Reply: Decodable {
            struct Status: Decodable { let state: String?; let msg: String? }
            let state: String
            let status: Status?
            let turn: Int?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: output) else { return nil }
        return TerminalState(isLive: reply.state == "live", status: reply.status?.state, message: reply.status?.msg, turn: reply.turn ?? 0)
    }

    private func call(_ arguments: [String], limit: Duration? = nil) async throws {
        let (status, _) = try await TerminalCommand.run(executable, arguments, limit: limit ?? self.limit)
        guard status == 0 else { throw Failed(arguments: Array(arguments.prefix(2)), status: status) }
    }
}

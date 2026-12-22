import Foundation
import RecorderCore

public enum RexLocator {
    /// The server Rex keeps up to date for this user, then the one inside the app. Rex puts neither on the PATH of
    /// anything but its own terminals.
    public static func candidates(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [home.appendingPathComponent("Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"),
         URL(fileURLWithPath: "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")]
    }

    public static func find(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> URL? {
        candidates(home: home).first { isExecutable($0.path) }
    }
}

/// Rex through its command, `rex`. A terminal is a block of a session; the chat's block carries the terminal's name as
/// its label, so one a crashed app left behind is found again, and is closed without touching a pane the user put beside it.
public actor RexCLI: TerminalControl {
    public struct Failed: Error, Sendable, Equatable {
        public let arguments: [String]
        public let status: Int32
    }

    struct Block: Sendable, Equatable {
        let session: String
        let id: String
        /// `rex` acts on the terminal it was started in, or the focused one, unless both are named.
        var target: [String] { ["-s", session, "-b", id] }
    }

    public nonisolated let app = TerminalApp.rex
    private let executable: URL
    private var block: Block?
    private var turns = TurnCounter()

    public init(executable: URL) { self.executable = executable }

    public func run(name: String, folder: URL, argv: [String]) async throws {
        let session = try await sessionForNewTab()
        turns = TurnCounter()
        let output = try await call(["run", "-s", session, "-c", folder.path, "--label", name, "--focus=false", "--json", "--"] + argv)
        guard let created = Self.created(from: output) else { throw Failed(arguments: ["run"], status: 0) }
        block = Block(session: session, id: created.block)
        // The tab is named after the program in it otherwise, and every Claude Code would look the same
        if let window = created.window { _ = try? await call(["window", "rename", "-s", session, window, name]) }
    }

    public func send(_ text: String, to name: String) async throws {
        let target = try known().target
        try await call(["send"] + target + [text])
        try await call(["send-key"] + target + ["enter"])
    }

    public func terminal(_ name: String) async throws -> TerminalState? {
        guard let block else { return nil }
        guard var state = try await look(at: block) else { return nil }
        state.turn = turns.count(state.status)
        return state
    }

    /// Rex can wait for a terminal's end, not for its status, so the chat's own pause between two looks is the wait.
    public func wait(for name: String, seconds: Int) async {}

    public func press(_ keys: [String], in name: String) async throws { try await call(["send-key"] + known().target + keys) }

    public func screen(_ name: String) async -> String? {
        guard let block, let output = try? await call(["capture"] + block.target + ["--trim"]) else { return nil }
        return String(decoding: output, as: UTF8.self)
    }

    /// `run` has given it a tab.
    public func show(_ name: String) async {}

    public func interrupt(_ name: String) async {
        guard let block else { return }
        _ = try? await call(["send-key"] + block.target + ["escape"])
    }

    public func end(_ name: String) async {
        var ending = await blocks(named: name, limit: TerminalCommand.endLimit)
        // The user may have given it another label
        if let block, !ending.contains(block) { ending.append(block) }
        for block in ending { _ = try? await call(["block", "close", "-s", block.session, block.id], limit: TerminalCommand.endLimit) }
        block = nil
    }

    /// Only on a click. Looks again in case the terminal closed or the user already answered in Rex.
    public func focusPendingChat() async -> Bool {
        for block in await blocks(named: TerminalChat.terminalName) {
            guard !Task.isCancelled else { return false }
            guard let state = try? await look(at: block), state.isLive, state.status == "blocked" else { continue }
            return (try? await call(["focus", "-s", block.session, block.id])) != nil
        }
        return false
    }

    // MARK: What Rex answers

    /// Rex does not count turns, so they are counted here: one has ended each time the status leaves `working` for one
    /// at rest. Waiting on the person is within a turn, and what comes before the first `working` is Claude Code starting.
    struct TurnCounter {
        private var ended = 0
        private var isWorking = false

        mutating func count(_ status: String?) -> Int {
            switch status {
            case "working": isWorking = true
            case "done", "idle", "error":
                if isWorking { ended += 1 }
                isWorking = false
            default: break
            }
            return ended
        }
    }

    static func created(from output: Data) -> (block: String, window: String?)? {
        struct Reply: Decodable { let block_ids: [String]; let window_id: String? }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: output), let block = reply.block_ids.first else { return nil }
        return (block, reply.window_id)
    }

    static func blocks(named name: String, in session: String, from output: Data) -> [Block] {
        struct Reply: Decodable {
            struct Item: Decodable { let block_id: String; let label: String? }
            let blocks: [Item]
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: output) else { return [] }
        return reply.blocks.filter { $0.label == name }.map { Block(session: session, id: $0.block_id) }
    }

    static func sessions(from output: Data) -> [String] {
        struct Reply: Decodable {
            struct Item: Decodable { let session_id: String }
            let sessions: [Item]
        }
        return (try? JSONDecoder().decode(Reply.self, from: output))?.sessions.map(\.session_id) ?? []
    }

    /// The session the Rex app on this Mac has open. Apps on other machines connect to the same server, not over its
    /// socket.
    static func openSession(from output: Data) -> String? {
        struct Reply: Decodable {
            struct Client: Decodable {
                struct Info: Decodable { let kind: String? }
                struct Principal: Decodable { let transport: String? }
                let info: Info?
                let principal: Principal?
                let session_ids: [String]?
            }
            let clients: [Client]
        }
        return (try? JSONDecoder().decode(Reply.self, from: output))?.clients
            .first { $0.info?.kind == "app" && $0.principal?.transport == "unix" && $0.session_ids?.isEmpty == false }?
            .session_ids?.first
    }

    /// `status` is `program_status`'s answer, `process` is `process`'s.
    static func terminal(status: Data, process: Data) -> TerminalState? {
        struct Status: Decodable {
            struct Record: Decodable { let id: String?; let state: String; let msg: String? }
            let records: [Record]
        }
        struct Process: Decodable {
            struct Exit: Decodable {}
            let last_exit: Exit?
        }
        guard let status = try? JSONDecoder().decode(Status.self, from: status),
              let process = try? JSONDecoder().decode(Process.self, from: process) else { return nil }
        // The record without an id is the program's own; the others are of parts of its work
        let own = status.records.first { $0.id == nil }
        // A tab whose program failed soon after it started stays open, with nothing running
        return TerminalState(isLive: process.last_exit == nil, status: own?.state, message: own?.msg)
    }

    // MARK: rex

    private func known() throws -> Block {
        guard let block else { throw TerminalChatError.ended(.rex) }
        return block
    }

    /// nil: no such block.
    private func look(at block: Block) async throws -> TerminalState? {
        async let status = TerminalCommand.run(executable, ["block", "call"] + block.target + ["program_status"])
        async let process = TerminalCommand.run(executable, ["block", "call"] + block.target + ["process"])
        let answers = try await (status, process)
        guard answers.0.0 == 0, answers.1.0 == 0 else { return nil }
        return Self.terminal(status: answers.0.1, process: answers.1.1)
    }

    private func sessionForNewTab() async throws -> String {
        if let clients = try? await call(["client", "ls", "--json"]), let open = Self.openSession(from: clients) { return open }
        if let first = Self.sessions(from: try await call(["ls", "--json"])).first { return first }
        struct Reply: Decodable { let session_id: String }
        return try JSONDecoder().decode(Reply.self, from: try await call(["new", "--json"])).session_id
    }

    private func blocks(named name: String, limit: Duration = TerminalCommand.limit) async -> [Block] {
        guard let output = try? await call(["ls", "--json"], limit: limit) else { return [] }
        var found: [Block] = []
        for session in Self.sessions(from: output) {
            guard let output = try? await call(["block", "ls", "-s", session, "--json"], limit: limit) else { continue }
            found += Self.blocks(named: name, in: session, from: output)
        }
        return found
    }

    @discardableResult
    private func call(_ arguments: [String], limit: Duration = TerminalCommand.limit) async throws -> Data {
        let (status, output) = try await TerminalCommand.run(executable, arguments, limit: limit)
        guard status == 0 else { throw Failed(arguments: Array(arguments.prefix(2)), status: status) }
        return output
    }
}

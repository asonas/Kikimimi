import Foundation
import RecorderCore

/// Finds the `claude` program. An app opened from the Finder has no shell, so no PATH to search: these are the places
/// the usual ways of installing it put it, the first that holds an executable wins.
public enum ClaudeCodeLocator {
    /// The installer's own folder, mise's install and its shim, then Homebrew's two prefixes.
    public static func candidates(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [home.appendingPathComponent(".local/bin/claude"),
         home.appendingPathComponent(".local/share/mise/installs/claude/latest/claude"),
         home.appendingPathComponent(".local/share/mise/shims/claude"),
         URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
         URL(fileURLWithPath: "/usr/local/bin/claude")]
    }

    public static func find(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> URL? {
        candidates(home: home).first { isExecutable($0.path) }
    }
}

extension ReferenceReader {
    /// The reader this choice names. Claude Code that cannot be found reads nothing, and never falls back to a plain GET:
    /// the user chose to read pages another way, and the pages come back bare for the summary or chat to say so.
    public func makeReading(locate: () -> URL? = { ClaudeCodeLocator.find() }) -> any ReferenceReading {
        switch self {
        case .direct: ReferenceFetcher()
        case .claudeCode(let model):
            if let executable = locate() { ClaudeCodeReader(model: model, executable: executable) } else { UnreadReferences() }
        }
    }
}

/// Reads no page: every URL comes back bare.
struct UnreadReferences: ReferenceReading {
    func fetch(_ urls: [URL]) async throws -> [ReferencePage] {
        try Task.checkCancellation()
        return ReferenceURLs.distinct(urls).map { ReferencePage(url: $0, failure: .unavailable) }
    }
}

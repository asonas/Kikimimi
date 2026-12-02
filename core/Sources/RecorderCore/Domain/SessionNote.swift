import Foundation

public struct SessionNote: Sendable, Equatable, Codable, Identifiable {
    public enum Kind: Sendable, Equatable, Codable {
        case url(URL), memo(String)

        private enum Keys: String, CodingKey { case kind, url, text }
        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            switch try values.decode(String.self, forKey: .kind) {
            case "url": self = .url(try values.decode(URL.self, forKey: .url))
            case "memo": self = .memo(try values.decode(String.self, forKey: .text))
            default: throw DecodingError.dataCorruptedError(forKey: .kind, in: values, debugDescription: "Unknown note kind")
            }
        }
        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: Keys.self)
            switch self {
            case .url(let url): try values.encode("url", forKey: .kind); try values.encode(url, forKey: .url)
            case .memo(let text): try values.encode("memo", forKey: .kind); try values.encode(text, forKey: .text)
            }
        }
    }
    public let id: UUID
    public let kind: Kind
    public let at: Date
    public let hostSeconds: Double

    public init(id: UUID = UUID(), kind: Kind, at: Date = Date(),
                clock: () -> Double = { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }) {
        self.id = id; self.kind = kind; self.at = at; self.hostSeconds = clock()
    }

    public static func classify(_ input: String) -> Kind? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let matches = detector.matches(in: text, range: range)
            if matches.count == 1, matches[0].range == range, let url = matches[0].url,
               ["http", "https"].contains(url.scheme?.lowercased() ?? "") { return .url(url) }
        }
        return .memo(text)
    }

    public func timelineSeconds(in meta: SessionMeta) -> Double {
        if let origin = meta.tracks.present.compactMap({ $0.1.firstSampleHostSeconds }).min() {
            return max(0, hostSeconds - origin)
        }
        return max(0, at.timeIntervalSince(meta.startedAt))
    }
}

public struct ReferenceRecord: Sendable, Equatable, Codable {
    public let url: URL
    public let title: String?
    public let oneLine: String?
    public let noteID: UUID
    public init(url: URL, title: String? = nil, oneLine: String? = nil, noteID: UUID) {
        self.url = url; self.title = title; self.oneLine = oneLine; self.noteID = noteID
    }
}

public struct NoteReferenceLine: Sendable, Equatable {
    public let url: URL
    public let title: String?
    public let oneLine: String?
    public let timelineSeconds: Double
    public init(url: URL, title: String? = nil, oneLine: String? = nil, timelineSeconds: Double) {
        self.url = url; self.title = title; self.oneLine = oneLine; self.timelineSeconds = timelineSeconds
    }
}

/// One URL or memo as the recording's detail page lists it, in the order it was entered.
public struct SessionNoteRow: Sendable, Equatable, Identifiable {
    public enum Content: Sendable, Equatable {
        case url(URL, title: String?, oneLine: String?)
        case memo(String)
    }
    public let id: UUID
    public let timelineSeconds: Double
    public let content: Content

    /// A URL takes the title and one-line description a summary run fetched for it, when there is one.
    public static func rows(notes: [SessionNote], references: [ReferenceRecord], meta: SessionMeta) -> [SessionNoteRow] {
        notes.map { note in
            let content: Content
            switch note.kind {
            case .memo(let text): content = .memo(text)
            case .url(let url):
                let record = references.first { $0.noteID == note.id }
                    ?? references.first { $0.url.absoluteString == url.absoluteString }
                content = .url(url, title: record?.title, oneLine: record?.oneLine)
            }
            return SessionNoteRow(id: note.id, timelineSeconds: note.timelineSeconds(in: meta), content: content)
        }
    }
}

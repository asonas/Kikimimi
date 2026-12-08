import Foundation

/// The parts of `tokenizer.json` and `processor_config.json` transcription needs: special-token ids for the prompt, and
/// decoding. The model only emits tokens, so text is never encoded.
struct CohereTokenizer: Sendable {
    private let pieces: [String]
    private let special: [Bool]
    private let ids: [String: Int]

    private struct File: Decodable {
        let model: Model
        let addedTokens: [Added]
        struct Model: Decodable { let vocab: [String: Int] }
        struct Added: Decodable { let id: Int, content: String, special: Bool }
    }

    init(url: URL) throws {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let file = try decoder.decode(File.self, from: Data(contentsOf: url))
        self.init(vocab: file.model.vocab, special: Dictionary(file.addedTokens.filter(\.special).map { ($0.content, $0.id) },
                                                                  uniquingKeysWith: { first, _ in first }))
    }

    /// `special` maps each special token to its id; it may repeat entries of `vocab`.
    init(vocab: [String: Int], special: [String: Int]) {
        let all = vocab.merging(special) { _, added in added }
        let size = (all.values.max() ?? -1) + 1
        var pieces = [String](repeating: "", count: size), flags = [Bool](repeating: false, count: size)
        for (piece, id) in all where id >= 0 { pieces[id] = piece }
        for id in special.values where id >= 0 { flags[id] = true }
        self.pieces = pieces; self.special = flags; ids = all
    }

    var count: Int { pieces.count }
    func id(of token: String) -> Int? { ids[token] }

    /// The prompt template's tokens with its `{slot}`s filled, or nil if any is not a token.
    func prompt(_ template: [String], slots: [String: String]) -> [Int]? {
        var ids: [Int] = []
        for entry in template {
            var token = entry
            for (slot, value) in slots { token = token.replacingOccurrences(of: "{\(slot)}", with: value) }
            guard let id = id(of: token) else { return nil }
            ids.append(id)
        }
        return ids
    }

    /// As `tokenizer.decode(ids, skip_special_tokens=True).strip()`: special tokens dropped, `▁` read as a space,
    /// `<0xNN>` pieces read as bytes of UTF-8 (a byte sequence that is not UTF-8 reads as U+FFFD), surrounding
    /// whitespace removed.
    func decode(_ ids: [Int]) -> String {
        var bytes: [UInt8] = []
        for id in ids where id >= 0 && id < pieces.count && !special[id] {
            let piece = pieces[id]
            if let byte = Self.byte(piece) { bytes.append(byte) } else { bytes += piece.replacingOccurrences(of: "▁", with: " ").utf8 }
        }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func byte(_ piece: String) -> UInt8? {
        guard piece.utf8.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">") else { return nil }
        return UInt8(piece.dropFirst(3).prefix(2), radix: 16)
    }
}

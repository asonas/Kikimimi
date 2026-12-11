import Foundation

/// How one word of the vocabulary is written as a line, wherever it is shown as text: the proposals the chat model is
/// asked to write, the vocabulary it and the summary are given, and the proposals in an exported note. One grammar, so a
/// line the model reads is the shape it is asked to write.
public enum VocabularyLine {
    /// `- 「ききみみ」「キキミミ」→「Kikimimi」：製品名`, or `- 「WhisperKit」：ライブラリ名` for a word with nothing misheard.
    /// `transform` is applied to each piece of text, never to the grammar around it: the prompt escapes there, the note
    /// puts each piece on one line.
    public static func text(term: String, heard: [String], note: String?, transform: (String) -> String = { $0 }) -> String {
        let heard = heard.map { "「\(transform($0))」" }.joined()
        return "- " + (heard.isEmpty ? "" : heard + "→") + "「\(transform(term))」" + (note.map { "：" + transform($0) } ?? "")
    }
}

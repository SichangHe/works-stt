import Foundation

/// Words the speaker is likely to say (names, jargon), given to Qwen3-ASR as the text of its system prompt,
/// so "Tokio" is not written "Tokyo". One or more words per line in `~/.config/wstt/vocabulary.txt`; `#` at the start of a word starts a comment.
enum Vocabulary {
    /// Keeps the prompt short: the Core ML decoder has a fixed cache shared with the audio and the transcript.
    static let maxCharacters = 600

    /// Read for every decode, so an edit applies without restarting `wstt serve`. A missing file means no hint.
    static func load(configDirectory: URL = ControlSocket.directory) -> String {
        let file = configDirectory.appendingPathComponent("vocabulary.txt")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return "" }
        return parse(text)
    }

    /// The entries joined by ", ", up to `maxCharacters`; later entries that do not fit are left out.
    static func parse(_ text: String) -> String {
        var result = ""
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace).prefix { !$0.hasPrefix("#") }   // "C#" is a word
            let entry = words.joined(separator: " ")
            if entry.isEmpty { continue }
            let next = result.isEmpty ? entry : result + ", " + entry
            if next.count > maxCharacters { break }
            result = next
        }
        return result
    }
}

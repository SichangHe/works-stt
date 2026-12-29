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

    /// This many words in the hint's order are taken as a repeat of it.
    static let repeatedWords = 6

    /// Whether `text` has `repeatedWords` neighbouring words or three neighbouring entries of `hint` in its order, or is nothing but one or two of them
    /// (a short unclear sound can come out as one entry).
    /// A false alarm only costs the hint for that segment.
    static func echoes(_ hint: String, in text: String) -> Bool {
        func words(_ text: some StringProtocol) -> [String] {
            text.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
        }
        let entries = hint.components(separatedBy: ", ").map { words($0) }.filter { !$0.isEmpty }
        let heard = words(text)
        func contains(_ run: [String]) -> Bool {
            run.count <= heard.count && (0...(heard.count - run.count)).contains { heard[$0..<($0 + run.count)].elementsEqual(run) }
        }
        // The hint may be prose, of which the model can repeat any part.
        let all = words(hint)
        if all.count >= Self.repeatedWords, (0...(all.count - Self.repeatedWords)).contains(where: { contains(Array(all[$0..<($0 + Self.repeatedWords)])) }) {
            return true
        }
        return entries.indices.contains { first in
            if first + 3 <= entries.count, contains(entries[first..<(first + 3)].flatMap { $0 }) { return true }
            if heard == entries[first] { return true }
            return first + 2 <= entries.count && heard == entries[first] + entries[first + 1]
        }
    }
}

import Foundation

/// The decoder sometimes gets stuck on a short unclear sound and repeats one word until it is force-stopped:
/// a 4 s clip came out as "Oh," twelve times (2026-12-22). Such a tail says nothing about what was spoken.
enum DecoderLoop {
    /// People do repeat a word a few times ("no, no, no"), so only longer runs count as a loop.
    /// The MLX library force-stops after 24 looping tokens: 8 repeats of a three-token word.
    static let minimumRepeats = 8

    /// `text` without a trailing run of at least `minimumRepeats` of the same word (case and punctuation ignored).
    static func strip(_ text: String) -> String {
        var words = text.split(whereSeparator: \.isWhitespace)
        func key(_ word: Substring) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }
        // The forced stop can come in the middle of the last word.
        if words.count > 1, let last = words.last, key(words[words.count - 2]).hasPrefix(key(last)), key(words[words.count - 2]) != key(last) {
            words.removeLast()
        }
        guard let last = words.last.map(key), !last.isEmpty else { return text }
        let run = words.reversed().prefix { key($0) == last }.count
        guard run >= minimumRepeats else { return text }
        return text[..<words[words.count - run].startIndex].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

import Foundation

/// With a forced language the model writes a filler for any sound: silence and noise gave "Okay.", "Oh." and
/// "I'm not sure." (27 of 27 clips, 2026-12-23). Left to detect the language, it answers that there is no speech.
enum SpeechCheck {
    /// The words those fillers are made of, and close relatives. Only text of nothing else is decoded a second time:
    /// checking every short text doubled the time of a spoken command (0.46 s to 0.91 s on an M1).
    static let fillers: Set<String> = [
        "okay", "ok", "oh", "ah", "uh", "um", "hmm", "mm", "huh", "the", "a", "i", "i'm", "not", "sure", "so", "and", "you",
        "yeah", "well", "thank", "thanks", "bye",
    ]
    /// Shorter audio is mostly a spoken command: the vocabulary list would slow it (by 0.25 s) and help little.
    static let hintMinimumSamples = 40_000

    /// Tokens that speech of this length can need at most: a list or loop written out for a short sound stops early.
    static func tokenLimit(samples: Int) -> Int { 32 + 10 * samples / 16_000 }

    static func hint(samples: Int) -> String { samples < hintMinimumSamples ? "" : Vocabulary.load() }

    static func isFiller(_ text: String) -> Bool {
        let words = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
        return !words.isEmpty && words.allSatisfy { fillers.contains(String($0)) }
    }

    /// `decode(hint, language)`, made empty when the text is only fillers and the model hears no speech without `language`.
    static func transcribe(
        language: String?, hint: String, decode: (_ hint: String, _ language: String?) throws -> String
    ) rethrows -> String {
        let text = try Vocabulary.transcribe(hint: hint) { try decode($0, language) }
        guard language != nil, isFiller(text) else { return text }
        return try decode("", nil).isEmpty ? "" : text
    }
}

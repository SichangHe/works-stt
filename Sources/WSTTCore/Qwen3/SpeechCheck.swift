import Foundation

/// With a forced language the model writes a filler for any sound: silence and noise gave "Okay.", "Oh." and
/// "I'm not sure." (27 of 27 clips, 2026-12-23). Left to detect the language, it answers that there is no speech.
enum SpeechCheck {
    /// The words those fillers are made of, and close relatives. Only text of nothing else is decoded a second time:
    /// checking every short text doubled the time of a spoken command (0.46 s to 0.91 s on an M1).
    static let fillers: Set<String> = [
        "okay", "ok", "oh", "ah", "uh", "um", "hmm", "mm", "huh", "the", "a", "i", "i'm", "not", "sure", "so", "and", "you",
        "yeah", "well", "thank", "thanks", "bye", "sorry",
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

    /// `decode(hint, language)`. On a sound that is not speech the model can write out the hint it was given (a 4 s clip
    /// gave all 24 entries, 2026-12-23), or fillers. After either, the text is empty when the model hears no speech
    /// without `language`; decoding again with it at once turned such echoes into "I'm sorry." (4 of 20 noise clips).
    static func transcribe(
        language: String?, hint: String, decode: (_ hint: String, _ language: String?) throws -> String
    ) rethrows -> String {
        let text = try decode(hint, language)
        let echoed = Vocabulary.echoes(hint, in: text)
        guard echoed || (language != nil && isFiller(text)) else { return text }
        let detected = try decode("", nil)
        if detected.isEmpty || (echoed && language == nil) { return detected }
        return echoed ? try decode("", language) : text
    }
}

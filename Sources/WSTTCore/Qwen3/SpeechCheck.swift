import Foundation

/// With a forced language the model writes a filler for any sound: silence and noise gave "Okay.", "Oh." and
/// "I'm not sure." (27 of 27 clips, 2026-12-23). Left to detect the language, it answers that there is no speech.
enum SpeechCheck {
    /// The words those fillers are made of, and close relatives. Only text of nothing else is decoded a second time:
    /// checking every short text doubled the time of a spoken command (0.46 s to 0.91 s on an M1).
    static let fillers: Set<String> = [
        "okay", "ok", "oh", "ah", "uh", "um", "hmm", "mm", "huh", "the", "a", "i", "i'm", "not", "sure", "so", "and", "you",
        "yeah", "well", "thank", "thanks", "bye", "sorry",
        // Names of sounds, written for coughs, laughter, a phone, a knock (51 of 128 clips of 2 s got text, 2026-12-24).
        "hey", "aye", "ahem", "pfft", "phew", "whoa", "wow", "woo", "whoo", "yay", "yippee", "ouch",
        "cough", "coughs", "coughing", "laugh", "laughs", "laughter", "laughing", "sneeze", "sneezes", "sigh", "sighs",
        "breath", "breathing", "cry", "cries", "crying", "woof", "bark", "barks", "meow", "beep", "beeps", "ringtone",
        "siren", "sirens", "emergency", "vehicle", "fire", "truck", "knock", "knocks", "tick", "tock", "click", "clicks",
        "rattle", "buzz", "ding", "music", "applause",
    ]
    /// "Hahaha", "Ahhh", "Ohh", "Mmm".
    private static let drawnOut = "^((ha|he|ho)+h?|[aou]+h+|h[ma]+|m+)$"
    /// Shorter audio is mostly a spoken command: the vocabulary list would slow it (by 0.25 s) and help little.
    static let hintMinimumSamples = 40_000

    /// Tokens that speech of this length can need at most: a list or loop written out for a short sound stops early.
    static func tokenLimit(samples: Int) -> Int { 32 + 10 * samples / 16_000 }

    static func hint(samples: Int) -> String { samples < hintMinimumSamples ? "" : Vocabulary.load() }

    static func isFiller(_ text: String) -> Bool {
        let words = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
        return !words.isEmpty && words.allSatisfy { fillers.contains(String($0)) || $0.range(of: drawnOut, options: .regularExpression) != nil }
    }

    /// Spoken commands, which must stay fast also after some silence; no sound was ever written as one of them.
    private static let commands: Set<String> = [
        "attention", "back", "cancel", "delete", "no", "potato", "restart", "send", "start", "stop", "tomato", "tornado", "undo", "yes",
    ]

    /// Audio too long for a quick command with a word a second at most: a sound, or a word between pauses.
    static func isSparse(_ text: String, samples: Int) -> Bool {
        guard samples >= hintMinimumSamples else { return false }
        let words = text.lowercased().split { !($0.isLetter || $0.isNumber) }
        if words.allSatisfy({ commands.contains(String($0)) }) { return false }
        let unspaced = text.unicodeScalars.filter { $0.value >= 0x3040 && $0.properties.isAlphabetic }.count   // Chinese and Japanese have no spaces
        return max(words.count, unspaced) <= samples / 16_000
    }

    /// `decode(hint, language)`. On a sound that is not speech the model can write out the hint it was given (a 4 s clip
    /// gave all 24 entries, 2026-12-23), or fillers. After either, the text is empty when the model hears no speech
    /// without `language`; decoding again with it at once turned such echoes into "I'm sorry." (4 of 20 noise clips).
    /// Without `language` 198 of 203 real sounds gave no text, and 98 of 99 spoken single words did (2026-12-24).
    static func transcribe(
        samples: Int, language: String?, hint: String, decode: (_ hint: String, _ language: String?) throws -> String
    ) rethrows -> String {
        let text = try decode(hint, language)
        let echoed = Vocabulary.echoes(hint, in: text)
        guard echoed || (language != nil && !text.isEmpty && (isFiller(text) || isSparse(text, samples: samples))) else { return text }
        let detected = try decode("", nil)
        if detected.isEmpty || (echoed && language == nil) { return detected }
        return echoed ? try decode("", language) : text
    }
}

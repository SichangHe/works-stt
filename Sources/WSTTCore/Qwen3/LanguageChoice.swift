import Foundation

/// What `--language` asks for:
/// - nothing: the model names the language itself;
/// - one code (`en`): that language is forced;
/// - a list (`en,zh`): the languages the speaker uses, the usual one first. The model still names the language, but audio
///   it names outside the list is decoded again as the first one, and so is audio of `weakWords` words or fewer
///   that it names another language of the list: a short word alone is too little evidence of a switch.
///
/// Why: with detection, Qwen3-ASR wrote a lone "potato" in Thai. Measured with the reference weights, not with this app, on
/// ASCEND (Mandarin-English conversation) for `en,zh`: English clips written in Chinese characters fell from 7.0 % to
/// 2.1 %; the price is Chinese clips written in English, up from 2.2 % to 12.7 %. Put the language spoken most first.
struct LanguageChoice: Equatable {
    /// Lower-case language codes, the usual one first.
    let codes: [String]
    /// A switch away from the first language needs more words than this (a Han character counts as a word).
    static let weakWords = 3

    init(_ language: String?) {
        codes = (language ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    /// The code to force on the first decode, if any.
    var forced: String? { codes.count == 1 ? codes[0] : nil }

    /// `decode(hint, language)` gives the text and, when `language` is nil, the language the model named.
    /// Both decodes pass `SpeechCheck`, so a sound without speech stays empty.
    func transcribe(
        hint: String, decode: (_ hint: String, _ language: String?) throws -> (text: String, language: String?)
    ) rethrows -> String {
        var named: String?
        let text = try SpeechCheck.transcribe(language: forced, hint: hint) { hint, language in
            let decoded = try decode(hint, language)
            named = decoded.language
            return decoded.text
        }
        guard let first = again(text, named: named) else { return text }
        return try SpeechCheck.transcribe(language: first, hint: hint) { try decode($0, $1).text }
    }

    /// The code to decode again with, or nil to keep `text`. Nothing heard stays nothing: forced to a language, the model
    /// writes a word for silence.
    func again(_ text: String, named: String?) -> String? {
        guard codes.count > 1, !text.isEmpty, let named = named?.lowercased() else { return nil }
        let names = codes.map { Self.names[$0] ?? $0 }
        if named == names[0] { return nil }
        return names.contains(named) && Self.words(text) > Self.weakWords ? nil : codes[0]
    }

    /// Words of `text`; each Han character is one.
    static func words(_ text: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            if (0x3400...0x9FFF).contains(scalar.value) {
                count += 1
                inWord = false
            } else if scalar.properties.isWhitespace {
                inWord = false
            } else if !inWord, CharacterSet.alphanumerics.contains(scalar) {
                count += 1
                inWord = true
            }
        }
        return count
    }

    /// Qwen3-ASR's name for each language code, lower case.
    static let names: [String: String] = [
        "zh": "chinese", "en": "english", "yue": "cantonese", "ar": "arabic", "de": "german", "fr": "french",
        "es": "spanish", "pt": "portuguese", "id": "indonesian", "it": "italian", "ko": "korean", "ru": "russian",
        "th": "thai", "vi": "vietnamese", "ja": "japanese", "tr": "turkish", "hi": "hindi", "ms": "malay",
        "nl": "dutch", "sv": "swedish", "da": "danish", "fi": "finnish", "pl": "polish", "cs": "czech",
        "fil": "filipino", "fa": "persian", "el": "greek", "hu": "hungarian", "mk": "macedonian", "ro": "romanian",
    ]
}

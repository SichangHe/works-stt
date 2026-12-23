import Foundation

/// With a forced language the model writes a filler for any sound: silence and noise gave "Okay.", "Oh." and
/// "I'm not sure." (27 of 27 clips, 2026-12-23). Left to detect the language, it answers that there is no speech.
enum SpeechCheck {
    /// Fillers are short even for 10 s of noise; longer text is not decoded a second time.
    static let shortText = 8

    /// `decode(hint, language)`, made empty when the text is short and the model hears no speech without `language`.
    static func transcribe(
        language: String?, hint: String = Vocabulary.load(), decode: (_ hint: String, _ language: String?) throws -> String
    ) rethrows -> String {
        let text = try Vocabulary.transcribe(hint: hint) { try decode($0, language) }
        guard language != nil, !text.isEmpty, text.split(whereSeparator: \.isWhitespace).count <= shortText else { return text }
        return try decode("", nil).isEmpty ? "" : text
    }
}

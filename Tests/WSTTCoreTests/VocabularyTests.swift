import XCTest

@testable import WSTTCore

final class VocabularyTests: XCTestCase {
    func testParseSkipsCommentsAndBlankLines() {
        XCTAssertEqual(Vocabulary.parse("# Rust\nTokio\n\n  work stealing  # scheduler\r\njemalloc\n"), "Tokio, work stealing, jemalloc")
        XCTAssertEqual(Vocabulary.parse("\n# nothing\n"), "")
        XCTAssertEqual(Vocabulary.parse("C# # language\n"), "C#")
    }

    func testParseStopsAtTheLimitOnAWholeEntry() {
        let entries = (0..<200).map { "word\($0)" }
        let hint = Vocabulary.parse(entries.joined(separator: "\n"))
        XCTAssertLessThanOrEqual(hint.count, Vocabulary.maxCharacters)
        XCTAssertTrue(entries.contains(String(hint.split(separator: " ").last!)))
    }

    func testMissingFileGivesNoHint() {
        XCTAssertEqual(Vocabulary.load(configDirectory: URL(fileURLWithPath: "/nonexistent")), "")
    }

    func testEncodeTakesLongestPiecesAndDecodesBack() {
        let words = ["T", "o", "k", "i", "To", "Tok", "io", ",", " ", " Arc", "A", "r", "c"]
        let tokenizer = Qwen3Tokenizer(pieces: Dictionary(uniqueKeysWithValues: words.enumerated().map { ($0.offset, Array($0.element.utf8)) }))
        XCTAssertEqual(tokenizer.encode("Tokio, Arc"), [5, 6, 7, 9])
        XCTAssertEqual(tokenizer.decode(tokenizer.encode("Tokio, Arc")), "Tokio, Arc")
        XCTAssertEqual(tokenizer.encode(""), [])
    }

    func testEchoOfTheHintIsDecodedAgainWithoutIt() {
        let hint = "Tokio, Arc, jemalloc, poll, polled, ghost code, Verus"
        for echo in ["Tokio, Arc, jemalloc, poll, polled, ghost code, Verus.", "Okay. Arc, jemalloc, poll", "Ghost code, Verus.", "Tokio.", "ghost code"] {
            XCTAssertEqual(SpeechCheck.transcribe(samples: 16_000, language: nil, hint: hint) { hint, _ in hint.isEmpty ? "plain" : echo }, "plain", echo)
        }
        for speech in ["", "Tokio polls the Arc.", "In Verus, the ghost code is erased.", "We use Tokio, Arc and jemalloc."] {
            XCTAssertEqual(SpeechCheck.transcribe(samples: 16_000, language: nil, hint: hint) { hint, _ in hint.isEmpty ? "plain" : speech }, speech, speech)
        }
        XCTAssertFalse(Vocabulary.echoes("", in: "anything"))
        let prose = "Notes about the async runtime Tokio. The executor polls a future, and its waker can wake the queued task."
        XCTAssertTrue(Vocabulary.echoes(prose, in: "So the async runtime Tokio. The executor polls."))
        XCTAssertFalse(Vocabulary.echoes(prose, in: "Does the executor of Tokio poll the queued task?"))
    }
}

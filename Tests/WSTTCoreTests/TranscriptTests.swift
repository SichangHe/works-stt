import WSTTCore
import XCTest

final class TranscriptTests: XCTestCase {
    private func document(_ pieces: [(speaker: String, text: String)]) -> TranscriptDocument {
        let lines = pieces.enumerated().map {
            TranscriptLine(
                speaker: $0.element.speaker, startSeconds: Double($0.offset), endSeconds: Double($0.offset + 1),
                text: $0.element.text)
        }
        return TranscriptDocument(text: "unused", lines: lines)
    }

    func testSeveralSpeakersGiveOneNamedLinePerTurn() {
        let result = document([("1", "Hello"), ("1", "there"), ("2", "General"), ("2", "Kenobi")])
        XCTAssertEqual(result.rendered, "Speaker 1: Hello there\nSpeaker 2: General Kenobi")
    }

    func testAnUnlabeledStretchStaysWithTheTurnBeforeIt() {
        let result = document([("1", "Hello"), ("unknown", "there"), ("2", "hi")])
        XCTAssertEqual(result.rendered, "Speaker 1: Hello there\nSpeaker 2: hi")
    }

    func testOneSpeakerOrNoLinesGivePlainText() {
        XCTAssertEqual(document([("1", "Hello"), ("unknown", "there")]).rendered, "Hello there")
        XCTAssertEqual(TranscriptDocument(text: "plain text").rendered, "plain text")
    }
}

import XCTest

@testable import WSTTCore

final class SpeechCheckTests: XCTestCase {
    private func run(_ forced: String, detected: String, language: String? = "en") -> (text: String, decodes: Int) {
        var decodes = 0
        let text = SpeechCheck.transcribe(language: language, hint: "") { _, language in
            decodes += 1
            return language == nil ? detected : forced
        }
        return (text, decodes)
    }

    func testFillerForNoiseIsDropped() {
        XCTAssertEqual(run("I'm not sure. Okay.", detected: "").text, "")
    }

    func testShortSpeechKeepsTheForcedLanguage() {
        XCTAssertEqual(run("Attention.", detected: "二天神。").text, "Attention.")
    }

    func testLongTextAndDetectionAreDecodedOnce() {
        let long = "Why is the ticket closed after the poll is over"
        XCTAssertTrue(run(long, detected: "") == (long, 1))
        XCTAssertTrue(run("unused", detected: "Okay.", language: nil) == ("Okay.", 1))
    }
}

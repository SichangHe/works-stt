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

    func testEchoOfTheHintOnNoiseIsDropped() {
        let hint = "Tokio, Arc, jemalloc, poll"
        for (detected, expected) in [("", ""), ("嗯。", "Restart it.")] {
            let text = SpeechCheck.transcribe(language: "en", hint: hint) { given, language in
                language == nil ? detected : given.isEmpty ? "Restart it." : hint
            }
            XCTAssertEqual(text, expected)
        }
    }

    func testSpokenFillerKeepsTheForcedLanguage() {
        XCTAssertEqual(run("Okay.", detected: "好。").text, "Okay.")
    }

    func testCommandsSpeechAndDetectionAreDecodedOnce() {
        for text in ["Back.", "Tomato.", "Attention.", "Stop.", "I'm not sure about the poll.", ""] {
            XCTAssertTrue(run(text, detected: "") == (text, 1), text)
        }
        XCTAssertTrue(run("unused", detected: "Okay.", language: nil) == ("Okay.", 1))
    }
}

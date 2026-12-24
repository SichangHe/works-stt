import XCTest

@testable import WSTTCore

final class SpeechCheckTests: XCTestCase {
    private func run(_ forced: String, detected: String, language: String? = "en", samples: Int = 16_000) -> (text: String, decodes: Int) {
        var decodes = 0
        let text = SpeechCheck.transcribe(samples: samples, language: language, hint: "") { _, language in
            decodes += 1
            return language == nil ? detected : forced
        }
        return (text, decodes)
    }

    func testFillerForNoiseIsDropped() {
        XCTAssertEqual(run("I'm not sure. Okay.", detected: "").text, "")
    }

    func testNamesOfSoundsAreDropped() {
        for text in ["Cough cough.", "Laughter.", "Hahahahahahahahah.", "Oh, hey! Oh, hey!", "Ahhhh!", "Beep beep beep."] {
            XCTAssertEqual(run(text, detected: "").text, "", text)
        }
        XCTAssertEqual(run("Hey, open the fire truck page.", detected: "").text, "Hey, open the fire truck page.")
    }

    func testFewWordsInLongAudioAreCheckedAgain() {
        XCTAssertEqual(run("The mouse.", detected: "", samples: 80_000).text, "")
        XCTAssertEqual(run("Paris.", detected: "巴黎。", samples: 80_000).text, "Paris.")
        XCTAssertTrue(run("Stop.", detected: "", samples: 80_000) == ("Stop.", 1))
        XCTAssertEqual(run("请重新启动那台小服务器。", detected: "", language: "zh", samples: 80_000).decodes, 1)
        XCTAssertEqual(run("Please restart the small server now.", detected: "", samples: 80_000).decodes, 1)
    }

    func testEchoOfTheHintOnNoiseIsDropped() {
        let hint = "Tokio, Arc, jemalloc, poll"
        for (detected, expected) in [("", ""), ("嗯。", "Restart it.")] {
            let text = SpeechCheck.transcribe(samples: 16_000, language: "en", hint: hint) { given, language in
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

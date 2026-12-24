import XCTest

@testable import WSTTCore

final class LanguageChoiceTests: XCTestCase {
    /// The text and the languages asked for, when detection hears `text` as `named` and forcing the first language gives `forced`.
    private func run(_ language: String?, heard text: String, as named: String?, forced: String = "") -> (text: String, asked: [String?]) {
        var asked: [String?] = []
        let result = LanguageChoice(language).transcribe(hint: "") { _, language in
            asked.append(language)
            return language == nil ? (text, named) : (forced, nil)
        }
        return (result, asked)
    }

    func testParsesNothingOneCodeAndAList() {
        XCTAssertEqual(LanguageChoice(nil).codes, [])
        XCTAssertNil(LanguageChoice(nil).forced)
        XCTAssertEqual(LanguageChoice("en").forced, "en")
        XCTAssertEqual(LanguageChoice(" EN , zh ").codes, ["en", "zh"])
        XCTAssertNil(LanguageChoice("en,zh").forced)
    }

    func testCountsWordsAndHanCharacters() {
        XCTAssertEqual(LanguageChoice.words("don't stop 这个 app。"), 5)
        XCTAssertEqual(LanguageChoice.words("Tornado。"), 1)
        XCTAssertEqual(LanguageChoice.words(""), 0)
    }

    func testWithoutAListNothingChanges() {
        XCTAssertTrue(run(nil, heard: "โพเตโต", as: "Thai", forced: "Potato.") == ("โพเตโต", [nil]))
        XCTAssertTrue(run("en", heard: "โพเตโต", as: "Thai", forced: "Potato.") == ("Potato.", ["en"]))
    }

    func testALanguageOutsideTheListIsDecodedAgainAsTheFirst() {
        XCTAssertTrue(run("en,zh", heard: "โพเตโต", as: "Thai", forced: "Potato.") == ("Potato.", [nil, "en"]))
    }

    func testAFewWordsOfALaterLanguageAreDecodedAgainAsTheFirst() {
        XCTAssertTrue(run("en,zh", heard: "特别丑。", as: "Chinese", forced: "Tomato.") == ("Tomato.", [nil, "en"]))
        XCTAssertTrue(run("zh,en", heard: "Next one.", as: "English", forced: "下一个。") == ("下一个。", [nil, "zh"]))
    }

    func testALongerTextOfALaterLanguageAndTheFirstLanguageAreKept() {
        XCTAssertTrue(run("en,zh", heard: "这是哪个中文模型？", as: "Chinese", forced: "x") == ("这是哪个中文模型？", [nil]))
        XCTAssertTrue(run("en,zh", heard: "Okay.", as: "English", forced: "x") == ("Okay.", [nil]))
        XCTAssertTrue(run("en,zh", heard: "Potato.", as: nil, forced: "x") == ("Potato.", [nil]))
    }

    func testSilenceStaysEmpty() {
        XCTAssertTrue(run("en,zh", heard: "", as: "None", forced: "Oh.") == ("", [nil]))
    }
}

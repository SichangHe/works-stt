import XCTest

@testable import WSTTCore

final class DecoderLoopTests: XCTestCase {
    func testDropsALoopedTail() {
        let loop = "Oh, " + Array(repeating: "oh,", count: 11).joined(separator: " ")
        XCTAssertEqual(DecoderLoop.strip(loop), "")
        XCTAssertEqual(DecoderLoop.strip("Restart it. " + loop), "Restart it.")
    }

    func testKeepsOrdinaryRepetition() {
        for text in ["No, no, no, no, stop.", "no no no no no", "", "...", "Restart it."] {
            XCTAssertEqual(DecoderLoop.strip(text), text)
        }
    }
}

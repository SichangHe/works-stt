import XCTest

@testable import WSTTCore

final class PausesTests: XCTestCase {
    private func tone(_ seconds: Double) -> [Float] { (0..<Int(seconds * 16_000)).map { 0.2 * sin(Float($0) * 0.1) } }
    private func quiet(_ seconds: Double) -> [Float] { (0..<Int(seconds * 16_000)).map { $0 % 2 == 0 ? 0.0002 : -0.0002 } }

    func testALongPauseIsShortenedAndSpeechIsKept() {
        let result = Pauses.shorten(tone(1) + quiet(2) + tone(1))
        XCTAssertEqual(Double(result.count) / 16_000, 2.3, accuracy: 0.05)
        XCTAssertEqual(result.filter { abs($0) > 0.001 }.count, (tone(1) + tone(1)).filter { abs($0) > 0.001 }.count)
    }

    func testShortPausesSteadySoundAndSilenceAreUntouched() {
        for samples in [tone(1) + quiet(0.4) + tone(1), tone(3), [Float](repeating: 0, count: 48_000), [], tone(0.1)] {
            XCTAssertEqual(Pauses.shorten(samples), samples)
        }
    }

    func testEveryLongPauseIsShortened() {
        let result = Pauses.shorten(quiet(1) + tone(1) + quiet(1) + tone(1) + quiet(3))
        XCTAssertEqual(Double(result.count) / 16_000, 2.9, accuracy: 0.1)
    }
}

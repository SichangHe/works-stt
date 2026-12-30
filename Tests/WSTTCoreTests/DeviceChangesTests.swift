import XCTest

@testable import WSTTCore

final class DeviceChangesTests: XCTestCase {
    func testCalmTenSecondsAfterTheLastChangeOfAnyTake() {
        let changes = MicrophoneCapture.DeviceChanges()
        XCTAssertTrue(changes.calm(now: 100, defaultDevice: 1))
        changes.note(now: 100)
        XCTAssertFalse(changes.calm(now: 109, defaultDevice: 1))
        XCTAssertTrue(changes.calm(now: 111, defaultDevice: 1))
        // Another default device counts, also when the take keeps its own.
        XCTAssertFalse(changes.calm(now: 112, defaultDevice: 2))
        XCTAssertFalse(changes.calm(now: 121, defaultDevice: 2))
        XCTAssertTrue(changes.calm(now: 123, defaultDevice: 2))
        XCTAssertFalse(changes.calm(now: 124, defaultDevice: nil))
    }
}

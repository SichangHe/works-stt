import Foundation
import XCTest
@testable import WSTTCore

final class ObjectiveCExceptionTests: XCTestCase {
    func testAnExceptionBecomesAnErrorInsteadOfEndingTheProcess() {
        XCTAssertThrowsError(try catchingExceptions { NSException(name: .genericException, reason: "format mismatch").raise() }) {
            XCTAssertTrue("\($0)".contains("format mismatch"), "\($0)")
        }
    }

    func testResultsAndErrorsPassThrough() throws {
        XCTAssertEqual(try catchingExceptions { 7 }, 7)
        XCTAssertThrowsError(try catchingExceptions { throw CocoaError(.fileNoSuchFile) }) { XCTAssertTrue($0 is CocoaError) }
    }
}

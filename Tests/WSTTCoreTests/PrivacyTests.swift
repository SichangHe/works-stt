import Foundation
import XCTest

@testable import WSTTCore

final class PrivacyTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    func testNewDirectoryIsPrivate() throws {
        let url = root.appendingPathComponent("a/wstt")
        try ControlSocket.createPrivateDirectory(url, tighten: false)
        XCTAssertEqual(try mode(url), 0o700)
    }

    func testAnOpenDirectoryIsClosedOnlyWhenItIsOurs() throws {
        chmod(root.path, 0o755)
        try ControlSocket.createPrivateDirectory(root, tighten: false)
        XCTAssertEqual(try mode(root), 0o755)
        try ControlSocket.createPrivateDirectory(root, tighten: true)
        XCTAssertEqual(try mode(root), 0o700)
    }

    func testLogIsPrivateAndEmptied() throws {
        let log = root.appendingPathComponent("serve.log")
        ControlSocket.startPrivateLog(log.path)
        XCTAssertEqual(try mode(log), 0o600)
        try Data("old words".utf8).write(to: log)
        chmod(log.path, 0o644)
        ControlSocket.startPrivateLog(log.path)
        XCTAssertEqual(try mode(log), 0o600)
        XCTAssertEqual(try Data(contentsOf: log).count, 0)
    }
}

final class BackendTests: XCTestCase {
    func testCoreMLIsNeverChosenWhereItCannotRun() {
        XCTAssertEqual(Qwen3Backend.choose(override: "coreml", macOS: 14), .mlx)
        XCTAssertEqual(Qwen3Backend.choose(override: "coreml", macOS: 15), .coreml)
        XCTAssertEqual(Qwen3Backend.choose(override: nil, macOS: 15), .mlx)
        XCTAssertEqual(Qwen3Backend.choose(override: nil, macOS: 26), .coreml)
        XCTAssertEqual(Qwen3Backend.choose(override: "mlx", macOS: 26), .mlx)
        XCTAssertEqual(Qwen3Backend.choose(override: "typo", macOS: 26), .coreml)
    }
}

import XCTest

@testable import WSTTCore

final class AssetCacheTests: XCTestCase {
    func testOnlyACompleteSnapshotIsUsedWithoutTheNetwork() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("snapshot"), manifest = base.appendingPathComponent("manifest")
        let blob = base.appendingPathComponent("blob")
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: blob)
        try Data("x".utf8).write(to: root.appendingPathComponent("a"))
        XCTAssertFalse(Qwen3Assets.isVerified(manifest: manifest, root: root), "no manifest")

        try "1 a\n1 sub/b".write(to: manifest, atomically: true, encoding: .utf8)
        XCTAssertFalse(Qwen3Assets.isVerified(manifest: manifest, root: root), "file not linked yet")

        try fm.createSymbolicLink(atPath: root.appendingPathComponent("sub/b").path, withDestinationPath: blob.path)
        XCTAssertTrue(Qwen3Assets.isVerified(manifest: manifest, root: root))

        try Data().write(to: blob)
        XCTAssertFalse(Qwen3Assets.isVerified(manifest: manifest, root: root), "blob truncated")

        try fm.removeItem(at: blob)
        XCTAssertFalse(Qwen3Assets.isVerified(manifest: manifest, root: root), "blob deleted")
    }
}

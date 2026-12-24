import XCTest

@testable import WSTTCore

final class JoinedSegmentsTests: XCTestCase {
    /// Answers with the length of the audio it was given.
    private struct Engine: Qwen3Engine {
        func transcribe(_ samples: [Float], language: String?) async throws -> String { "\(samples.count / 16_000) s" }
        func transcribe(_ samples: [Float], language: String?, unlessStaleAt deadline: Date?) async throws -> String? {
            try await transcribe(samples, language: language)
        }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [JoinedSegments] = []
        func add(_ item: JoinedSegments) { lock.lock(); items.append(item); lock.unlock() }
        var all: [JoinedSegments] { lock.lock(); defer { lock.unlock() }; return items }
    }

    /// 9 s of sound and 1 s of silence: one segment.
    private let sentence = (0..<160_000).map { $0 < 144_000 ? 0.2 * sin(Float($0) * 0.1) : 0 }

    private func run(_ sentences: Int, joins: Bool) async throws -> (segments: [SpeechSegment], joined: [JoinedSegments]) {
        let log = Log()
        let session = Qwen3Session(
            engine: Task { Engine() }, language: nil, keepAudio: false, live: true, onJoined: joins ? { log.add($0) } : nil)
        for _ in 0..<sentences {
            for start in stride(from: 0, to: sentence.count, by: 1_600) { session.append(Array(sentence[start..<(start + 1_600)])) }
            try await Task.sleep(for: .milliseconds(200))
        }
        return (try await session.finish(), log.all)
    }

    func testNeighboursAreHeardAgainAsOneUpToTheLimit() async throws {
        let (segments, joined) = try await run(4, joins: true)
        XCTAssertGreaterThanOrEqual(segments.count, 4)
        XCTAssertEqual(joined.first.map { [$0.first, $0.last] }, [0, 1])
        for join in joined {
            XCTAssertLessThan(join.first, join.last)
            XCTAssertLessThanOrEqual(Int(join.text.split(separator: " ")[0])!, 28)
        }
    }

    func testOneSegmentOrNoReaderJoinsNothing() async throws {
        let one = try await run(1, joins: true)
        XCTAssertEqual(one.joined, [])
        let off = try await run(3, joins: false)
        XCTAssertEqual(off.joined, [])
    }

    func testTheOptionIsParsedAndOffByDefault() throws {
        guard case .record(let off) = try CLIParser.parse(["record"]), case .record(let on) = try CLIParser.parse(["record", "--join"]) else {
            return XCTFail("record expected")
        }
        XCTAssertFalse(off.join)
        XCTAssertTrue(on.join)
        XCTAssertThrowsError(try CLIParser.parse(["transcribe", "a.wav", "--join"]))
    }
}

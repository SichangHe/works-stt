import XCTest

@testable import WSTTCore

final class JoinedSegmentsTests: XCTestCase {
    /// Says one word for each second it was given.
    private struct Engine: Qwen3Engine {
        var heard: HeardLengths?
        func transcribe(_ samples: [Float], language: String?) async throws -> String { Array(repeating: "s", count: samples.count / 16_000).joined(separator: " ") }
        func transcribe(_ samples: [Float], language: String?, unlessStaleAt deadline: Date?) async throws -> String? {
            try await transcribe(samples, language: language)
        }
        func transcribeInTurns(_ samples: [Float], language: String?, wanted: @Sendable () -> Bool) async throws -> String? {
            XCTAssertLessThanOrEqual(samples.count, 28 * 16_000)
            heard?.add(samples.count)
            return wanted() ? try await transcribe(samples, language: language) : nil
        }
    }

    private final class HeardLengths: @unchecked Sendable {
        private let lock = NSLock()
        private var most = 0
        func add(_ length: Int) { lock.lock(); most = max(most, length); lock.unlock() }
        var longest: Int { lock.lock(); defer { lock.unlock() }; return most }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [JoinedSegments] = []
        func add(_ item: JoinedSegments) { lock.lock(); items.append(item); lock.unlock() }
        var all: [JoinedSegments] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var indexes: Set<Int> = []
        func add(_ index: Int) { lock.lock(); indexes.insert(index); lock.unlock() }
        func has(_ range: ClosedRange<Int>) -> Bool { lock.lock(); defer { lock.unlock() }; return range.allSatisfy { indexes.contains($0) } }
    }

    /// 8 s of sound and 1 s of silence: one segment.
    private let sentence = (0..<144_000).map { $0 < 128_000 ? 0.2 * sin(Float($0) * 0.1) : 0 }

    private func run(_ sentences: Int, joins: Bool, tail: [Float] = [], piece: Int = 1_600) async throws -> (segments: [SpeechSegment], joined: [JoinedSegments]) {
        let log = Log()
        let seen = Seen()
        var onJoined: (@Sendable (JoinedSegments) -> Void)?
        if joins {
            onJoined = { join in
                XCTAssertTrue(seen.has(join.first...join.last), "a join came before its segments")
                log.add(join)
            }
        }
        let engine = Task<any Qwen3Engine, Error> { Engine() }
        let session = Qwen3Session(
            engine: engine, language: nil, keepAudio: false, live: true, onSegment: { seen.add($0.index) }, onJoined: onJoined)
        for _ in 0..<sentences {
            for start in stride(from: 0, to: sentence.count, by: piece) { session.append(Array(sentence[start..<min(sentence.count, start + piece)])) }
            try await Task.sleep(for: .milliseconds(200))
        }
        for start in stride(from: 0, to: tail.count, by: piece) { session.append(Array(tail[start..<min(tail.count, start + piece)])) }
        try await Task.sleep(for: .milliseconds(200))
        return (try await session.finish(), log.all)
    }

    func testNeighboursAreHeardAgainAsOneUpToTheLimit() async throws {
        let (segments, joined) = try await run(4, joins: true)
        XCTAssertGreaterThanOrEqual(segments.count, 4)
        XCTAssertEqual(joined.first.map { [$0.first, $0.last] }, [0, 1])
        for join in joined {
            XCTAssertLessThan(join.first, join.last)
        }
    }

    func testOverlappingTextsMeetAtSharedWords() {
        XCTAssertEqual(
            splicedText("We need a way. To spawn a local. Task on another worker.", "Task on another worker and that is the problem.", shared: 4),
            "We need a way. To spawn a local. Task on another worker and that is the problem.")
        // Heard with other words at the edges and another count.
        XCTAssertEqual(
            splicedText("One two, three four five six seven eight.", "Or five six seven eight nine ten.", shared: 5),
            "One two, three four five six seven eight nine ten.")
        // A repeated phrase, and a filler that only one hearing has.
        XCTAssertEqual(
            splicedText("Then we go more and more and more slowly", "more and more and more slowly today.", shared: 7),
            "Then we go more and more and more slowly today.")
        XCTAssertEqual(splicedText("a b c x y z a b c d e.", "A b c d e f a b c.", shared: 5), "a b c x y z a b c d e f a b c.")
        XCTAssertEqual(splicedText("我们今天讨论一下。这个问题。", "这个问题很重要。", shared: 4), "我们今天讨论一下。这个问题很重要。")
        XCTAssertNil(splicedText("One two three.", "Other words here.", shared: 2))
        XCTAssertNil(splicedText("One two. Three.", "Three four.", shared: 1))
        XCTAssertNil(splicedText("", "Three four.", shared: 0))
    }

    func testAHearingThatLostWordsDoesNotAgree() {
        XCTAssertTrue(hearingsAgree("One two. Three four.", "One two three for."))
        XCTAssertFalse(hearingsAgree("One two three four five six seven eight.", "One two three four five."))
        XCTAssertFalse(hearingsAgree("One two three.", "One two three and again one two three."))
        XCTAssertFalse(hearingsAgree("", "Thank you."))
        let said = (0..<20).map { "w\($0)" }
        XCTAssertFalse(hearingsAgree(said.joined(separator: " "), said[..<15].joined(separator: " ")))
        XCTAssertTrue(hearingsAgree("Um, " + said.joined(separator: " "), said.joined(separator: " ")))
    }

    /// Hears a word for each second of sound, numbered by its loudness, and ends each recording with a full stop.
    private struct Speaker: Qwen3Engine {
        func transcribe(_ samples: [Float], language: String?) async throws -> String {
            stride(from: 0, to: samples.count - 8_000, by: 16_000).compactMap { start in
                let peak = samples[start..<(start + 8_000)].map(abs).max()!
                return peak < 0.05 ? nil : "w\(Int((peak * 200).rounded()))"
            }.joined(separator: " ") + "."
        }
        func transcribe(_ samples: [Float], language: String?, unlessStaleAt deadline: Date?) async throws -> String? {
            try await transcribe(samples, language: language)
        }
        func transcribeInTurns(_ samples: [Float], language: String?, wanted: @Sendable () -> Bool) async throws -> String? {
            wanted() ? try await transcribe(samples, language: language) : nil
        }
    }

    /// Five sentences of 8 s; a word is spotted in the third when `commandInThird`.
    private func talk(commandInThird: Bool) async throws -> [JoinedSegments] {
        let log = Log()
        let engine = Task<any Qwen3Engine, Error> { Speaker() }
        let session = Qwen3Session(engine: engine, language: nil, keepAudio: false, live: true, onSegment: { _ in }, onJoined: { log.add($0) })
        for sentence in 0..<5 {
            for second in 0..<9 {
                let level = second == 8 ? 0 : 0.1 + Float(sentence * 8 + second) * 0.005
                let sound = (0..<16_000).map { $0 < 15_200 || second < 7 ? level * (($0 / 20) % 2 == 0 ? 1 : -1) : 0 }
                for start in stride(from: 0, to: sound.count, by: 1_600) { session.append(Array(sound[start..<(start + 1_600)])) }
                if commandInThird, sentence == 2, second == 4 { session.wordSpotted(at: 22 * 16_000 + 8_000) }
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        _ = try await session.finish()
        return log.all
    }

    func testNothingIsJoinedAcrossACommand() async throws {
        let joins = try await talk(commandInThird: true)
        XCTAssertFalse(joins.isEmpty)
        for join in joins { XCTAssertFalse((join.first...join.last).contains(2), "\(join.first)-\(join.last)") }
    }

    func testEveryCutGoesWhileTheSpeakerTalksOn() async throws {
        let joins = try await talk(commandInThird: false)
        let last = try XCTUnwrap(joins.last)
        XCTAssertEqual(joins.map(\.first), Array(repeating: 0, count: joins.count))
        XCTAssertGreaterThanOrEqual(last.last, 3)
        XCTAssertEqual(last.text.filter { $0 == "." }.count, 1, last.text)
        let words = last.text.dropLast().split(separator: " ")
        XCTAssertEqual(Set(words).count, words.count, "a word came twice: \(last.text)")
    }

    func testAJoinWaitsForNewSpeech() async throws {
        let silent = try await run(2, joins: true, tail: [Float](repeating: 0, count: 48_000))
        XCTAssertEqual(silent.joined, [])
        let short = try await run(2, joins: true, tail: Array(sentence[..<8_000]))
        XCTAssertEqual(short.joined, [])
        let talking = try await run(2, joins: true, tail: Array(sentence[..<32_000]))
        XCTAssertEqual(talking.joined.map { [$0.first, $0.last] }, [[0, 1]])
    }

    /// Segments of these lengths in seconds, each with a pause at its end.
    private func joins(lengths: [Int], heard: HeardLengths? = nil) async throws -> [[Int]] {
        let log = Log()
        let engine = Task<any Qwen3Engine, Error> { Engine(heard: heard) }
        let session = Qwen3Session(engine: engine, language: nil, keepAudio: false, live: true, onSegment: { _ in }, onJoined: { log.add($0) })
        for length in lengths {
            let sound = (0..<(length * 16_000)).map { $0 < (length - 1) * 16_000 ? 0.2 * sin(Float($0) * 0.1) : 0 }
            for start in stride(from: 0, to: sound.count, by: 1_600) { session.append(Array(sound[start..<(start + 1_600)])) }
            try await Task.sleep(for: .milliseconds(200))
        }
        _ = try await session.finish()
        return log.all.map { [$0.first, $0.last] }
    }

    func testTwoLongNeighboursAreJoinedUpTo28Seconds() async throws {
        let long = try await joins(lengths: [13, 13, 9])
        XCTAssertEqual(long.first, [0, 1])
        let tooLong = try await joins(lengths: [15, 15, 9])
        XCTAssertFalse(tooLong.contains([0, 1]), "\(tooLong)")
        let three = HeardLengths()
        _ = try await joins(lengths: [9, 9, 9, 9], heard: three)
        XCTAssertGreaterThan(three.longest, 17 * 16_000)
        XCTAssertLessThanOrEqual(three.longest, 20 * 16_000, "three segments are heard as one only up to 20 s")
    }

    func testSpeechInShortPiecesCounts() async throws {
        let talking = try await run(2, joins: true, tail: Array(sentence[..<32_000]), piece: 1_365)
        XCTAssertEqual(talking.joined.map { [$0.first, $0.last] }, [[0, 1]])
    }

    func testShortPiecesAreCutAtAPauseToo() async throws {
        // Silence, then speech at a normal level with its only pause after 10 s.
        let speech = (0..<240_000).map { $0 < 8_000 || (160_000..<176_000).contains($0) ? 0 : 0.1 * sin(Float($0) * 0.1) }
        for piece in [320, 1_365, 1_600, 4_096] {
            let session = Qwen3Session(engine: Task<any Qwen3Engine, Error> { Engine() }, language: nil, keepAudio: false, live: true)
            for start in stride(from: 0, to: speech.count, by: piece) { session.append(Array(speech[start..<min(speech.count, start + piece)])) }
            let first = try await session.finish()[0]
            XCTAssertTrue((168_000...176_000).contains(first.endSample), "pieces of \(piece): cut at \(first.endSample)")
        }
    }

    func testALateSegmentIsDroppedOnlyForNewerSpeech() async throws {
        struct Late: Qwen3Engine {
            func transcribe(_ samples: [Float], language: String?) async throws -> String { "kept" }
            func transcribe(_ samples: [Float], language: String?, unlessStaleAt deadline: Date?) async throws -> String? { deadline == nil ? "kept" : nil }
        }
        for (sentences, kept) in [(1, 1), (3, 1)] {
            // The model is ready only after all of the speech, however slow this machine is.
            let (fed, allFed) = AsyncStream<Void>.makeStream()
            let session = Qwen3Session(
                engine: Task<any Qwen3Engine, Error> { for await _ in fed {}; return Late() }, language: nil, keepAudio: false, live: true)
            // Silence first, so that the noise level is known; the last sentence ends in 2 s of silence.
            let speech = [Float](repeating: 0, count: 8_000) + (0..<sentences).flatMap { _ in sentence } + [Float](repeating: 0, count: 16_000)
            for start in stride(from: 0, to: speech.count, by: 1_600) { session.append(Array(speech[start..<min(speech.count, start + 1_600)])) }
            allFed.finish()
            let segments = try await session.finish()
            XCTAssertEqual(segments.filter { $0.text == "kept" && $0.endSample > (sentences - 1) * 144_000 + 8_000 && $0.startSample < sentences * 144_000 - 16_000 }.count, kept)
            XCTAssertTrue(segments.allSatisfy { $0.startSample >= (sentences - 1) * 144_000 - 8_000 }, "an older late segment is dropped")
        }
    }

    func testQuietSpeechIsNotAPause() async throws {
        // Syllables over room noise, one pause after 10 s; as loud as usual, and as quiet as some microphones give it.
        for gain: Float in [1, 0.1, 0.03] {
            let audio = (0..<224_000).map { i -> Float in
                let noise = Float((i * 7919) % 201 - 100) * 0.00002
                let silent = i < 8_000 || (160_000..<176_000).contains(i) || i % 4_800 > 4_000
                let voice: Float = silent ? 0 : 0.1 * sin(Float(i) * 0.1)
                return gain * (noise + voice)
            }
            let session = Qwen3Session(engine: Task<any Qwen3Engine, Error> { Engine() }, language: nil, keepAudio: false, live: true)
            for start in stride(from: 0, to: audio.count, by: 1_600) { session.append(Array(audio[start..<(start + 1_600)])) }
            let first = try await session.finish()[0]
            XCTAssertTrue((166_000...176_000).contains(first.endSample), "gain \(gain): cut at \(first.endSample)")
        }
    }

    func testRoomNoiseIsNotQuietSpeech() async throws {
        // A silent start, then noise that swells and fades between 0.0002 and 0.0013: a pause all along.
        let audio = (0..<160_000).map { i -> Float in
            i < 3_200 ? 0 : (0.001 + 0.0008 * sin(Float(i) * 0.0004)) * sin(Float(i) * 0.1)
        }
        let cuts = Texts()
        let session = Qwen3Session(
            engine: Task<any Qwen3Engine, Error> { Engine() }, language: nil, keepAudio: false, live: true, onSegment: { cuts.add("\($0.endSample)") })
        for start in stride(from: 0, to: audio.count, by: 1_600) { session.append(Array(audio[start..<(start + 1_600)])) }
        let segments = try await session.finish()
        XCTAssertEqual(segments, [], "noise gives no text")
        let first = try XCTUnwrap(cuts.all.compactMap { Int($0) }.min())
        XCTAssertTrue((104_000...128_000).contains(first), "cut at \(first)")
    }

    /// Counts its jobs and takes a moment for each.
    private actor Counting: Qwen3Engine {
        private(set) var lengths: [Int] = []
        func transcribe(_ samples: [Float], language: String?) async throws -> String {
            lengths.append(samples.count)
            try await Task.sleep(for: .milliseconds(20))
            return "\(samples.count)"
        }
        func transcribe(_ samples: [Float], language: String?, unlessStaleAt deadline: Date?) async throws -> String? {
            try await transcribe(samples, language: language)
        }
    }

    func testAPartialThatHeardAllTheSpeechIsTheSegment() async throws {
        let counting = Counting()
        let session = Qwen3Session(
            engine: Task<any Qwen3Engine, Error> { counting }, language: nil, keepAudio: false, live: true, onTail: { _ in })
        let audio = [Float](repeating: 0, count: 8_000) + sentence   // speech until 136000, cut 0.5 s later
        for start in stride(from: 0, to: 144_000, by: 1_600) {
            session.append(Array(audio[start..<(start + 1_600)]))
            if start > 120_000 { try await Task.sleep(for: .milliseconds(50)) }
        }
        let segments = try await session.finish()
        let lengths = await counting.lengths
        XCTAssertEqual(segments.map(\.endSample), [144_000])
        XCTAssertFalse(lengths.contains(144_000), "decoded again: \(lengths)")
        let heard = Int(segments[0].text)!
        XCTAssertTrue((139_200..<144_000).contains(heard), "the text is of \(heard) samples")
    }

    private final class Texts: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private func feed(_ session: Qwen3Session, _ audio: [Float], pause: Int = 10) async throws {
        for start in stride(from: 0, to: audio.count, by: 1_600) {
            session.append(Array(audio[start..<min(audio.count, start + 1_600)]))
            try await Task.sleep(for: .milliseconds(pause))
        }
    }

    private func room(_ seconds: Int) -> [Float] {
        (0..<(seconds * 16_000)).map { i in (0.0012 + 0.0005 * sin(Float(i) * 0.0004)) * sin(Float(i) * 0.1) }
    }

    func testSilenceIsNotDecodedAndTheTextIsRepeated() async throws {
        let counting = Counting()
        let texts = Texts()
        let order = Texts()
        let session = Qwen3Session(
            engine: Task<any Qwen3Engine, Error> { counting }, language: nil, keepAudio: false, live: true, onPartial: { texts.add($0) },
            onSegment: { order.add("\($0.index)") })
        try await feed(session, room(20))
        let silent = await counting.lengths
        XCTAssertLessThanOrEqual(silent.count, 2, "room noise was decoded: \(silent)")   // the first 2 s may be, the room is not known yet
        try await feed(session, Array(sentence[..<32_000]), pause: 50)
        let spoken = await counting.lengths.count
        XCTAssertGreaterThan(spoken, silent.count)
        try await feed(session, room(5), pause: 50)
        let after = await counting.lengths.count
        XCTAssertLessThanOrEqual(after - spoken, 2, "one hearing of the end, one that was running")
        let last = texts.all.suffix(2)
        XCTAssertEqual(last.first, last.last)
        XCTAssertFalse(last.last!.isEmpty)
        let segments = try await session.finish()
        XCTAssertTrue(segments.contains { $0.startSample <= 320_000 && $0.endSample >= 352_000 }, "the speech has no segment")
        XCTAssertEqual(order.all, (0..<order.all.count).map(String.init))
    }

    func testAHangingModelDoesNotSilenceTheStream() async throws {
        actor Hanging: Qwen3Engine {
            private var jobs = 0
            func transcribe(_ samples: [Float], language: String?) async throws -> String {
                jobs += 1
                if jobs == 2 { try await Task.sleep(for: .seconds(7)) }
                return "word \(jobs)"
            }
            func transcribe(_ samples: [Float], language: String?, unlessStaleAt deadline: Date?) async throws -> String? {
                try await transcribe(samples, language: language)
            }
        }
        let texts = Texts()
        let session = Qwen3Session(
            engine: Task<any Qwen3Engine, Error> { Hanging() }, language: nil, keepAudio: false, live: true, onPartial: { texts.add($0) })
        try await feed(session, Array(sentence[..<112_000]), pause: 100)   // 7 s; the second text hangs from about 2 s on
        XCTAssertEqual(texts.all.prefix(2), ["word 1", "word 1"])
        _ = try await session.finish()
    }

    func testTheHighPassKeepsWordsAndDropsRumble() {
        func gain(_ hertz: Double) -> Float {
            var filter = HighPass(cutoff: 150, rate: 16_000)
            let out = filter.filter((0..<32_000).map { Float(sin(2 * Double.pi * hertz * Double($0) / 16_000)) }[...])
            return out[16_000...].map(abs).max()!
        }
        XCTAssertLessThan(gain(40), 0.08)
        XCTAssertEqual(gain(150), 0.707, accuracy: 0.02)
        XCTAssertGreaterThan(gain(400), 0.98)
        XCTAssertGreaterThan(gain(4_000), 0.99)
    }

    func testARoomThatSwingsIsNotDecoded() async throws {
        let counting = Counting()
        let session = Qwen3Session(
            engine: Task<any Qwen3Engine, Error> { counting }, language: nil, keepAudio: false, live: true, onTail: { _ in })
        // Mostly 0.0002, a tenth of the time 0.0012, over a rumble of 0.003 at 40 Hz.
        let audio = (0..<320_000).map { i -> Float in
            let level: Float = i / 1_600 % 10 == 7 ? 0.0012 : 0.0002
            return 1.414 * (level * sin(Float(i % 16_000) * 0.1963495) + 0.003 * sin(Float(i % 16_000) * 0.01570796))
        }
        try await feed(session, audio, pause: 2)
        let lengths = await counting.lengths
        XCTAssertEqual(lengths, [])
        _ = try await session.finish()
    }

    func testTheModelRestsInStandbyAndHearsTheWakingWord() async throws {
        let counting = Counting()
        let segments = Texts()
        let texts = Texts()
        let session = Qwen3Session(
            engine: Task<any Qwen3Engine, Error> { counting }, language: nil, keepAudio: false, live: true, standby: true,
            onPartial: { texts.add($0) }, onSegment: { segments.add("\($0.startSample)-\($0.endSample)") })
        try await feed(session, Array((sentence + sentence + sentence)[...]), pause: 1)   // 27 s of speech and pauses
        var runs = await counting.lengths.count
        XCTAssertEqual(runs, 0)
        XCTAssertEqual(segments.all, [])
        // 1 s of silence, then a word of 1 s that is spotted at its end
        try await feed(session, room(1), pause: 1)
        try await feed(session, Array(sentence[..<16_000]), pause: 1)
        let word = session.samplesReceived
        let start = try XCTUnwrap(session.wake(at: word))
        XCTAssertTrue((word - 48_000...word - 16_000).contains(start), "from \(start), word at \(word)")
        XCTAssertFalse(session.isStandingBy)
        XCTAssertNil(session.wake(at: word), "awake already")
        try await feed(session, Array(sentence[..<48_000]), pause: 30)
        runs = await counting.lengths.count
        XCTAssertGreaterThan(runs, 0)
        XCTAssertNil(session.standBy(after: word - 16_000), "the client did not know of the word yet")
        let end = session.samplesReceived
        XCTAssertEqual(session.standBy(after: word), end)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(segments.all, ["\(start)-\(end)"], "what was said last is not lost")
        runs = await counting.lengths.count
        try await feed(session, sentence, pause: 1)
        let after = await counting.lengths.count
        XCTAssertEqual(after, runs)
        let result = try await session.finish()
        XCTAssertEqual(result.count, 1)
        let final = await counting.lengths.count
        XCTAssertEqual(final, runs, "the end of a take in standby")
    }

    func testAModeOpenedByHandStartsASecondEarlier() async throws {
        let session = Qwen3Session(
            engine: Task<any Qwen3Engine, Error> { Counting() }, language: nil, keepAudio: false, live: true, standby: true)
        XCTAssertEqual(session.wake(at: nil), 0, "before any audio")
        XCTAssertNotNil(session.standBy(after: 0))
        try await feed(session, room(5), pause: 0)
        let start = try XCTUnwrap(session.wake(at: nil))
        XCTAssertTrue((64_000...80_000).contains(start), "from \(start)")
        _ = try await session.finish()
    }

    func testNoModelOption() throws {
        guard case .record(let on) = try CLIParser.parse(["record", "--no-model", "--audio-to", "/tmp/p"]), case .record(let off) = try CLIParser.parse(["record"]),
            case .serve(let later) = try CLIParser.parse(["serve", "--no-model", "--model", "0.6b"]), case .serve(let now) = try CLIParser.parse(["serve"])
        else { return XCTFail("record and serve expected") }
        XCTAssertTrue(on.noModel)
        XCTAssertEqual(on.audioTo, "/tmp/p")
        XCTAssertFalse(off.noModel)
        XCTAssertTrue(later.loadsModelLater)
        XCTAssertFalse(now.loadsModelLater)
        for wrong in [["--standby", "ATTENTION"], ["--join"], ["--diarize"]] { XCTAssertThrowsError(try CLIParser.parse(["record", "--no-model"] + wrong)) }
        XCTAssertThrowsError(try CLIParser.parse(["transcribe", "--no-model"]))
    }

    func testStandbyCommandsAndOption() throws {
        XCTAssertEqual(StandbyCommand("live"), .live)
        XCTAssertEqual(StandbyCommand("standby 12.480"), .standby(seconds: 12.48))
        for wrong in ["", "standby", "standby -1", "standby nan", "live 3", "stop"] { XCTAssertNil(StandbyCommand(wrong), wrong) }
        guard case .record(let on) = try CLIParser.parse(["record", "--standby", "ATTENTION,TORNADO"]), case .record(let off) = try CLIParser.parse(["record"]) else {
            return XCTFail("record expected")
        }
        XCTAssertEqual(on.standby, ["ATTENTION", "TORNADO"])
        XCTAssertNil(off.standby)
        XCTAssertThrowsError(try CLIParser.parse(["record", "--standby", "ATTENTION", "--no-kws"]))
        XCTAssertTrue(usage.contains("--standby"))
    }

    func testADeadMicrophoneIsOpenedAgainWithGrowingPauses() throws {
        var watch = DeadCaptureWatch()
        var opened: [Double] = []
        for tick in 0..<400 where watch.check(zeros: true, now: Double(tick) / 2) { opened.append(Double(tick) / 2) }
        XCTAssertEqual(opened, [5, 15.5, 36, 76.5, 157])
        XCTAssertFalse(watch.check(zeros: false, now: 300))
        XCTAssertEqual(watch.pause, 80)
        XCTAssertFalse(watch.check(zeros: false, now: 460))
        XCTAssertEqual(watch.pause, 5)
        XCTAssertFalse(watch.check(zeros: true, now: 461))
        XCTAssertFalse(watch.check(zeros: false, now: 465))
        XCTAssertFalse(watch.check(zeros: true, now: 467))   // the zeros before the sound do not count
        guard case .record(let named) = try CLIParser.parse(["record", "--device", "MacBook Pro Microphone"]),
            case .record(let any) = try CLIParser.parse(["record", "--device", "default"]),
            case .record(let none) = try CLIParser.parse(["record"])
        else { return XCTFail("record expected") }
        XCTAssertEqual(named.device, "MacBook Pro Microphone")
        XCTAssertEqual(any.device, "")
        XCTAssertNil(none.device)
        XCTAssertNil(none.audioTo)
    }

    func testTheAudioPipeNeverBlocksAndKeepsTheClock() throws {
        signal(SIGPIPE, SIG_IGN)
        let path = NSTemporaryDirectory() + "wstt-pipe-\(UUID().uuidString)"
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        defer { unlink(path) }
        let pipe = AudioPipe(path: path)
        func second(_ value: Float) -> [Float] { [Float](repeating: value, count: 16_000) }
        func readAll(_ fd: Int32) -> [Int16] {
            var bytes: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var idle = 0
            while idle < 3 {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 { bytes += buffer[0..<count]; idle = 0 } else { idle += 1; usleep(20_000) }
            }
            return stride(from: 0, to: bytes.count - 1, by: 2).map { Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8) }
        }
        pipe.send(second(0.9))   // nobody reads: dropped
        usleep(300_000)
        let first = open(path, O_RDONLY | O_NONBLOCK)
        for _ in 0..<15 { pipe.send(second(0.5)) }   // 15 s into a pipe that holds 2 s
        usleep(200_000)
        var heard = readAll(first)
        pipe.send(second(0.25))
        heard += readAll(first)
        pipe.send(second(0.25))
        heard += readAll(first)
        for _ in 0..<200 where heard.count < 17 * 16_000 { pipe.send([]); heard += readAll(first) }
        XCTAssertEqual(heard.count, 17 * 16_000)
        XCTAssertEqual(heard.first, 16_383)
        XCTAssertTrue(heard.contains(0))
        XCTAssertEqual(heard.last, 8_191)
        close(first)
        pipe.send(second(0.5))   // the reader has gone
        usleep(300_000)
        let next = open(path, O_RDONLY | O_NONBLOCK)
        defer { close(next) }
        pipe.send(second(0.125))
        usleep(100_000)
        XCTAssertEqual(readAll(next).first, 4_095)
        pipe.finish()
    }

    func testTheLongestRunOfExactZerosIsFound() {
        XCTAssertEqual(Qwen3Session.longestZeros([0, 0, 0.1, 0, 0, 0, -0.1, 0][...]), 3)
        XCTAssertEqual(Qwen3Session.longestZeros([0.1][...]), 0)
    }

    func testDoneNeverComesBeforeTheText() async throws {
        let log = Texts()
        let session = Qwen3Session(
            engine: Task<any Qwen3Engine, Error> { Counting() }, language: nil, keepAudio: false, live: true, standby: true,
            onPartial: { if !$0.isEmpty { log.add("text") } }, onSegment: { if !$0.text.isEmpty { log.add("text") } },
            onDone: { log.add("\($0)") })
        func hear(_ audio: [Float]) async throws {
            for start in stride(from: 0, to: audio.count, by: 1_600) {
                session.append(Array(audio[start..<min(audio.count, start + 1_600)]))
                session.settle()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let word = (0..<16_000).map { 0.1 * sin(Float($0) * 0.1) }
        try await hear(room(5) + word)
        XCTAssertEqual(log.all.filter { $0 != "0" }, [], "standby is nobody's text")
        let said = session.samplesReceived
        let start = try XCTUnwrap(session.wake(at: said))
        session.wordSpotted(at: said)
        session.reportDone()
        XCTAssertEqual(log.all.last, "\(start)")
        try await hear(room(4))
        let live = log.all
        let first = try XCTUnwrap(live.firstIndex(of: "text"))
        XCTAssertTrue(live[..<first].allSatisfy { Int($0)! <= start }, "\(live)")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(live.last { $0 != "text" }.flatMap { Int($0) }), said)
        try await hear(word)
        let rest = try XCTUnwrap(session.standBy(after: said))
        session.reportDone()
        _ = try await session.finish()
        session.reportDone()
        let numbers = log.all.compactMap { Int($0) }
        XCTAssertEqual(numbers, numbers.sorted())
        XCTAssertGreaterThanOrEqual(numbers.last ?? 0, rest)
    }

    /// Every run on a whole segment takes 5 s, longer than late speech may wait, or fails the first `failures` times.
    private actor Slow: Qwen3Engine {
        private var failures: Int
        private let seconds: Int
        init(failures: Int = 0, seconds: Int = 0) { (self.failures, self.seconds) = (failures, seconds) }
        func transcribe(_ samples: [Float], language: String?) async throws -> String {
            if failures > 0 { failures -= 1; throw RecorderError.invalidAudioFile }
            return "words"
        }
        func transcribe(_ samples: [Float], language: String?, unlessStaleAt deadline: Date?) async throws -> String? {
            try await Task.sleep(for: .seconds(seconds))
            if let deadline, deadline < Date() { return nil }
            return try await transcribe(samples, language: language)
        }
    }

    func testInStandbyTakesLateSpeechIsKeptAndLossIsTold() async throws {
        for (engine, kept) in [(Slow(seconds: 5), true), (Slow(failures: 1), true), (Slow(failures: 2), false)] {
            let log = Texts()
            let session = Qwen3Session(
                engine: Task<any Qwen3Engine, Error> { engine }, language: nil, keepAudio: false, live: true, standby: true,
                onSegment: { if !$0.text.isEmpty { log.add("text") } },
                onDone: { log.add("done \($0)") }, onLost: { log.add("lost \($0) \($1)") })
            XCTAssertEqual(session.wake(at: nil), 0)
            session.append((0..<32_000).map { 0.1 * sin(Float($0) * 0.1) })
            XCTAssertEqual(session.standBy(after: 0), 32_000)
            session.append((0..<16_000).map { 0.1 * sin(Float($0) * 0.1) })   // newer speech waits
            _ = try await session.finish()
            XCTAssertEqual(log.all.contains("text"), kept)
            XCTAssertEqual(log.all.contains("lost 0 32000"), !kept)
            let told = try XCTUnwrap(log.all.firstIndex(of: kept ? "text" : "lost 0 32000"))
            XCTAssertFalse(log.all[..<told].contains { $0.hasPrefix("done") && Int($0.dropFirst(5))! > 0 })
            XCTAssertTrue(log.all[told...].contains { $0.hasPrefix("done") && Int($0.dropFirst(5))! >= 32_000 })
        }
    }

    func testSoundThatIsNoSpeechIsNotDecoded() async throws {
        for (speechAt, spottedAt, words): (ClosedRange<Double>?, Double?, Bool) in [(nil, nil, false), (12...13, nil, true), (nil, 12, true)] {
            let counting = Counting()
            let session = Qwen3Session(
                engine: Task<any Qwen3Engine, Error> { counting }, language: nil, keepAudio: false, live: true, onTail: { _ in })
            let noise = (0..<320_000).map { 0.05 * sin(Float($0) * 0.1) }   // 20 s as loud as speech
            for start in stride(from: 0, to: noise.count, by: 1_600) {
                let now = Double(start) / 16_000
                session.detectorSays(speaking: speechAt?.contains(now) == true, next: 1_600)
                session.append(Array(noise[start..<(start + 1_600)]))
                if let spottedAt, abs(now - spottedAt) < 0.01 { session.wordSpotted(at: session.samplesReceived) }
                try await Task.sleep(for: .milliseconds(5))
            }
            let segments = try await session.finish()
            XCTAssertEqual(!segments.isEmpty, words, "speech \(String(describing: speechAt)), word \(String(describing: spottedAt))")
            let runs = await counting.lengths.count
            XCTAssertEqual(runs > 0, words)
        }
    }

    func testSpeechStartsAndEndsOnce() {
        var stretch = SpeechStretch()
        let quiet = [Float](repeating: 0, count: 1_600)
        let loud = (0..<1_600).map { 0.1 * sin(Float($0) * 0.1) }
        let seen = ([quiet, quiet] + [loud, loud, quiet, loud] + [[Float]](repeating: quiet, count: 8)).map { stretch.feed($0) }
        XCTAssertEqual(seen.compactMap { $0 }, [true, false])
        XCTAssertEqual(seen.firstIndex(of: true), 2)
        XCTAssertEqual(seen.firstIndex(of: false), 10)
    }

    func testNoWordsAreMadeOfRoomNoise() async throws {
        for (live, gain): (Bool, Float) in [(true, 1), (true, 4), (false, 1)] {   // the engine answers any audio with words
            let session = Qwen3Session(
                engine: Task<any Qwen3Engine, Error> { Counting() }, language: nil, keepAudio: false, live: live, onTail: { _ in })
            let steady = (0..<320_000).map { gain * 0.0012 * sin(Float($0) * 0.1) }
            try await feed(session, steady, pause: 2)
            let segments = try await session.finish()
            XCTAssertEqual(segments, [], "live \(live), gain \(gain)")
        }
    }

    func testAQuietWordAfterSilenceIsHeard() async throws {
        for (gain, spotted): (Float, Bool) in [(0.03, false), (0.0005, true)] {
            let counting = Counting()
            let session = Qwen3Session(
                engine: Task<any Qwen3Engine, Error> { counting }, language: nil, keepAudio: false, live: true, onTail: { _ in })
            try await feed(session, [Float](repeating: 0, count: 320_000), pause: 1)
            var count = await counting.lengths.count
            XCTAssertEqual(count, 0)
            try await feed(session, sentence[..<8_000].map { $0 * gain })
            if spotted { session.wordSpotted(at: 328_000) }
            try await feed(session, [Float](repeating: 0, count: 16_000))
            count = await counting.lengths.count
            XCTAssertGreaterThan(count, 0, "gain \(gain)")
            _ = try await session.finish()
        }
    }

    func testAPartialWithoutTheLastWordsIsNotTheSegment() async throws {
        let counting = Counting()
        let session = Qwen3Session(
            engine: Task<any Qwen3Engine, Error> { counting }, language: nil, keepAudio: false, live: true, onTail: { _ in })
        session.append([Float](repeating: 0, count: 8_000))
        session.append(Array(sentence[..<32_000]))   // a partial of this
        try await Task.sleep(for: .milliseconds(100))
        session.append(Array(sentence[32_000..<48_000]))   // too early for a second one
        let segments = try await session.finish()
        XCTAssertEqual(segments.map(\.text), ["56000"])
    }

    func testNothingIsSentAfterTheAnswer() {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        let connection = JobConnection(fd: fds[1])
        connection.send("P", JobText(text: "a"))
        connection.send("D", JobText(text: "b"))
        connection.send("J", JobText(text: "c"))
        close(fds[1])
        var bytes = [UInt8](repeating: 0, count: 1_000)
        let count = read(fds[0], &bytes, bytes.count)
        close(fds[0])
        XCTAssertEqual(String(decoding: bytes[..<max(0, count)], as: UTF8.self), "P {\"text\":\"a\"}\nD {\"text\":\"b\"}\n")
    }

    func testARecordingIsNotCutAtAnEarlyPause() async throws {
        for (recorded, count) in [(true, 1), (false, 2)] {
            let session = Qwen3Session(
                engine: Task<any Qwen3Engine, Error> { Engine() }, language: nil, keepAudio: false, recorded: recorded)
            for start in stride(from: 0, to: sentence.count, by: 16_000) { session.append(Array(sentence[start..<(start + 16_000)])) }
            session.append(Array(sentence[..<48_000]))
            let segments = try await session.finish()
            XCTAssertEqual(segments.count, count)
        }
    }

    func testBackgroundIsParsedForFilesOnly() throws {
        guard case .transcribe(let options) = try CLIParser.parse(["transcribe", "a.wav", "--background"]) else { return XCTFail("transcribe expected") }
        XCTAssertTrue(options.background)
        XCTAssertThrowsError(try CLIParser.parse(["record", "--background"]))
        XCTAssertThrowsError(try CLIParser.parse(["transcribe", "--background"]))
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

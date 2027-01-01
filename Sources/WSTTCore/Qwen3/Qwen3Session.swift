import Foundation

public struct SpeechSegment: Sendable, Equatable {
    public let startSample: Int
    public let endSample: Int
    public let text: String
    /// The segment's place in the take (0, 1, 2, ...): stable once the segment is committed, so a client can track what it consumed by position.
    public var index: Int = 0
    public var startSeconds: Double { Double(startSample) / 16_000 }
    public var endSeconds: Double { Double(endSample) / 16_000 }
}

/// Neighbouring segments heard again as one recording, or as several that overlap by a segment.
public struct JoinedSegments: Sendable, Equatable {
    public let first: Int
    public let last: Int
    public let text: String
}

/// Streaming front end. `append` never waits on inference: it only copies samples and starts
/// background work. Audio is committed as a segment at a pause (after 8 s, a recording after 20 s) or by 30 s (20 s when live), so the
/// work left when recording stops is bounded by one segment regardless of total length.
/// Live takes never fall behind real time: a segment or partial that waited in the engine's queue longer than
/// `liveLagBudget` is dropped (its text is empty) when newer speech waits, so after a backlog (e.g. music decoding slowly) the newest audio
/// is transcribed next. Without this, the queue grew without bound and the stream went deaf until `wstt quit`.
/// A take with standby drops nothing: the model is awake only for speech somebody asked for.
public final class Qwen3Session: @unchecked Sendable {
    private static let rate = 16_000
    private let maxSegment: Int
    private let recorded: Bool
    /// A segment ends at the first pause after this much audio.
    private let pauseMinimum: Int
    /// The most audio heard again as one. Two neighbours may take more: in real dictation 33 of 230 pairs were longer than
    /// 20 s and none than 28 s, and the decoder takes about 30 s.
    private static let maxJoined = 20 * rate
    private static let maxPairJoined = 28 * rate
    /// Segments are heard again only after this much new speech, so a take that ends at a pause never waits for it.
    private static let speechBeforeJoin = rate
    private static let partialGapWhileJoining = 1.0
    /// How long live work may wait in the engine queue before it is dropped.
    static let liveLagBudget: TimeInterval = 4
    /// Silence at the end of a partial that shows its last word was over.
    private static let heardPause = rate / 5
    /// A client that hears nothing for 10 s takes the stream for dead; one model run can hang that long.
    private static let longestSilence: TimeInterval = 5
    /// 0.1 s frames after which the quietest tenth tells the noise of the room.
    private static let framesToKnowRoom = 20
    /// Kept of a silent piece: a word may begin softly in it, or be spotted a little later.
    private static let keptSilence = rate * 3 / 2
    private static let partialInterval: TimeInterval = 0.75   // spoken commands must start soon: an utterance ends on a repeated partial, so partials come often

    private let engine: Task<any Qwen3Engine, Error>
    private let language: String?
    private let keepAudio: Bool
    private let live: Bool
    private let onPartial: (@Sendable (String) -> Void)?
    private let onTail: (@Sendable (String) -> Void)?
    private let onSegment: (@Sendable (SpeechSegment) -> Void)?
    private let onJoined: (@Sendable (JoinedSegments) -> Void)?

    private let lock = NSLock()
    private var pending: [Float] = []
    private var pendingStart = 0
    private var all: [Float] = []
    private var tasks: [Task<SpeechSegment, Error>] = []
    private var finished: [Int: String] = [:]
    private var noiseFloor: Float = 0.05
    /// When the first audio came: more time than audio since then means that the capture lost some.
    private var firstAudio: Date?
    /// The last samples, fewer than one frame, that `noiseFloor` has not seen yet.
    private var unmeasured: [Float] = []
    private var partialTask: Task<String?, Never>?
    /// The newest partial of the unfinished segment: the text of its first `count` samples. When only a pause follows
    /// them, it is the segment's text too, and the segment needs no decoding of its own.
    private var heard: (count: Int, text: Task<String?, Never>)?
    private var heardText: String?
    /// When known text was last sent again.
    private var lastRepeat = Date.distantPast
    /// What the client was told last, and when.
    private var sent: (text: String, tail: String, at: Date)?
    /// Partials decoded for the unfinished segment.
    private var hearings = 0
    /// Loudness above 150 Hz of the 0.1 s frames of the last 10 s: rooms rumble below that, words do not need it.
    private var levels: [Float] = []
    private var highPass = HighPass(cutoff: 150, rate: Double(Qwen3Session.rate))
    private var measured = 0
    /// End of the newest sound that may be speech, in samples of the take.
    private var lastSound = 0
    private var lastSpotted = 0
    /// End of the newest speech the detector noticed; nil: no detector, loudness decides alone.
    private var lastSpeech: Int?
    private var partialNumber = 0
    private var lastPartial = Date.distantPast
    private var partialEnded = Date.distantPast
    private var joining = false
    private var total = 0
    /// The newest segments as one recording, as many as fit in `maxJoined`; kept only for `onJoined`.
    private var joined: [(index: Int, audio: [Float])] = []
    /// The newest text sent to `onJoined`; the next join goes on from it.
    private var joinedText: JoinedSegments?
    /// The newest segment that is never joined: a silent one, or one with a spotted word, which is a command or ends a message.
    private var notJoined = -1
    /// `joined` when it has two segments or more and was not heard yet.
    private var waitingJoin: (first: Int, last: Int, audio: [Float])?
    /// Segments whose start was not yet heard together with the segment before; each leaves by a join or by `logLeftCuts`.
    private var openCuts: Set<Int> = []
    /// Samples above the noise since the last segment.
    private var newSpeech = 0
    /// The newest segment with speech in it.
    private var newestSpoken = -1
    /// Segments whose text was given to `onSegment`.
    private var announced: Set<Int> = []
    private var draining = false
    /// The model rests, only the last `standbyAudio` are kept: `wake` hears a spotted word and what follows it.
    private var standingBy: Bool
    private static let standbyAudio = 3 * rate
    private var lastWake = 0
    private var standbySince = 0

    private let keepsLateSpeech: Bool
    private let onDone: (@Sendable (Int) -> Void)?
    /// Given the first and the end sample of a segment without its words: dropped, or the model failed twice.
    private let onLost: (@Sendable (Int, Int) -> Void)?
    /// Held while `onDone` runs, so that its numbers never go back.
    private let doneLock = NSLock()
    private var segmentStarts: [Int] = []
    /// The newest live text heard the take up to `end`; it is whole once the first `segments` segments have their text.
    private var liveText = (end: 0, segments: 0)
    /// The audio up to here was also seen by the spotter.
    private var settled = 0
    private var done = 0
    private var reportedDone = -1
    private var newestWord = 0

    public init(
        engine: Task<any Qwen3Engine, Error>, language: String?, keepAudio: Bool, live: Bool = false, recorded: Bool = false, standby: Bool = false,
        onPartial: (@Sendable (String) -> Void)? = nil,
        onTail: (@Sendable (String) -> Void)? = nil,
        onSegment: (@Sendable (SpeechSegment) -> Void)? = nil,
        onJoined: (@Sendable (JoinedSegments) -> Void)? = nil,
        onDone: (@Sendable (Int) -> Void)? = nil,
        onLost: (@Sendable (Int, Int) -> Void)? = nil
    ) {
        self.onDone = onDone
        self.onLost = onLost
        keepsLateSpeech = standby
        self.engine = engine
        self.language = language
        self.keepAudio = keepAudio
        self.live = live
        // A recording is all there already: longer segments cost no waiting, and each cut adds a full stop.
        self.recorded = recorded
        pauseMinimum = (recorded ? 20 : 8) * Self.rate
        self.maxSegment = (live ? 20 : 30) * Self.rate   // a cut mid-sentence adds a full stop and changes words (2026-12-22), so pieces are as long as the lag budget allows
        self.onPartial = onPartial
        self.onTail = onTail
        self.onSegment = onSegment
        self.onJoined = onJoined
        standingBy = standby
        if standby { sent = ("", "", Date()) }
    }

    public var isStandingBy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return standingBy
    }

    public var samplesReceived: Int {
        lock.lock()
        defer { lock.unlock() }
        return total
    }

    public func append(_ samples: [Float]) {
        lock.lock()
        if firstAudio == nil { firstAudio = Date().addingTimeInterval(-Double(samples.count) / Double(Self.rate)) }
        pending.append(contentsOf: samples)
        total += samples.count
        if keepAudio { all.append(contentsOf: samples) }
        updateNoiseFloor(samples)
        if standingBy {
            let extra = pending.count - Self.standbyAudio
            if extra > 0 {
                pending.removeFirst(extra)
                pendingStart += extra
            }
        } else {
            while let cut = nextCut() { commit(upTo: cut) }
            startJoin()
        }
        var known: String?
        if !standingBy, (onPartial != nil || onTail != nil) && partialTask == nil {
            // A cut is near: the partial that hears all of the speech starts with the pause, and no other one delays it.
            let cutIsNear = pending.count >= pauseMinimum - Self.rate / 2 && isQuiet(from: pending.count - Self.rate / 10)
            if !hasSound || (heardText != nil && heardAll(upTo: pending.count)) {
                known = knownText()
            } else if pending.count < Self.rate {
                // too short to be heard
            } else if cutIsNear {
                if isQuiet(from: pending.count - Self.heardPause) { startPartial() }
            } else if Date().timeIntervalSince(lastPartial) >= Self.partialInterval,
                // Partials of long audio follow each other without a gap, and a join gives way to all of them.
                !joining || Date().timeIntervalSince(partialEnded) >= Self.partialGapWhileJoining {
                startPartial()
            }
        }
        var output = known.map { (text: (finishedTexts() + [$0]).filter { !$0.isEmpty }.joined(separator: " "), tail: $0) }
        if output == nil, let sent, Date().timeIntervalSince(sent.at) >= Self.longestSilence { output = (sent.text, sent.tail) }
        if let output { sent = (output.text, output.tail, Date()) }
        lock.unlock()
        if let output {
            onPartial?(output.text)
            onTail?(output.tail)
        }
    }

    /// Ends the standby, for a word spotted at `at` or, with nil, for a mode opened by hand. Returns the sample from
    /// which the audio is transcribed: the quietest 0.1 s of 1.5 to 3 s before the word, so that it starts in no word.
    /// Nil when there was no standby.
    public func wake(at word: Int?) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        if let word { lastWake = max(lastWake, word) }
        guard standingBy else { return nil }
        standingBy = false
        let frame = Self.rate / 10
        let end = (word ?? total) - pendingStart
        let latest = word == nil ? end : end - Self.rate * 3 / 2
        let earliest = max(0, word == nil ? end - Self.rate : end - Self.standbyAudio)
        var best = Float.infinity
        var cut = min(earliest, pending.count)
        for start in stride(from: earliest, through: latest - frame, by: frame) where start + frame <= pending.count {
            let value = Self.rms(pending[start..<(start + frame)])
            if value < best { (best, cut) = (value, start + frame / 2) }
        }
        pending.removeFirst(cut)
        pendingStart += cut
        lastPartial = .distantPast
        newSpeech = 0
        return pendingStart
    }

    /// Lets the model rest. Audio that has no segment yet becomes one; the newest is also kept for `wake`, as a word may
    /// be half said. Nil, and nothing changes, when a word woke the session after `sample`, the newest the client knew.
    public func standBy(after sample: Int) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard !standingBy, !draining, sample + Self.rate / 20 >= lastWake else { return nil }
        let newest = Array(pending.suffix(Self.standbyAudio))
        if pending.count >= Self.rate / 4, hasSound { commit(upTo: pending.count) }
        partialTask?.cancel()
        partialTask = nil
        (heard, heardText, hearings, waitingJoin, joined) = (nil, nil, 0, nil, [])
        logLeftCuts("the speech ended first")
        pending = newest
        pendingStart = total - newest.count
        standingBy = true
        standbySince = total
        return total
    }

    /// The spotter noticed a word by `at`: it is transcribed also when it was as quiet as the room. With a sound in the
    /// second before, that was the word, and it needs no second hearing.
    public func wordSpotted(at: Int) {
        lock.lock()
        newestWord = max(newestWord, at)
        if at <= pendingStart, let index = segmentStarts.lastIndex(where: { $0 < at }) { stopJoining(at: index) }
        if lastHeard < at - Self.rate {
            lastSpotted = min(at, total)
            lastSound = lastSpotted
            if lastSpeech != nil { lastSpeech = lastSpotted }
        }
        lock.unlock()
    }

    /// A speech detector listens too, and `speaking` is what it says about the next `count` samples, before they are
    /// appended. Sound that it never takes for speech is not decoded: from noise alone the model writes sentences nobody said.
    public func detectorSays(speaking: Bool, next count: Int) {
        lock.lock()
        lastSpeech = speaking ? total + count : lastSpeech ?? 0
        lock.unlock()
    }

    /// The audio appended so far was also given to the spotter: tells `onDone` when a spotted word is behind it or a second
    /// has passed.
    public func settle() {
        lock.lock()
        settled = total
        lock.unlock()
        reportDone(always: false)
    }

    /// Gives `onDone` the sample before which everything said is in the texts given out so far, or had no words. Called
    /// after the text it speaks of. A lost segment counts as done, after `onLost`: its words never come.
    public func reportDone(always: Bool = true) {
        guard let onDone else { return }
        doneLock.lock()
        defer { doneLock.unlock() }
        lock.lock()
        done = max(done, computeDone())
        let now = done
        let wanted = always || now >= reportedDone + Self.rate || (reportedDone < newestWord && now >= newestWord)
        if wanted { reportedDone = now }
        lock.unlock()
        if wanted { onDone(now) }
    }

    private func computeDone() -> Int {
        let ready = tasks.indices.first { !announced.contains($0) } ?? tasks.count
        let live = ready >= liveText.segments ? liveText.end : 0
        if ready < tasks.count { return max(live, segmentStarts[ready]) }
        if draining { return total }
        // Audio in standby is nobody's text, and a word may still wake the model from 3 s before it.
        if standingBy { return standbySince }
        let heard = max(live, pendingStart)
        let nothingAfter = !hasSound || live >= lastHeard + Self.heardPause
        // The detector needs a moment to notice that speech began.
        let unsure = lastSpeech == nil ? 0 : Self.rate * 3 / 10
        return nothingAfter ? max(heard, min(measured, settled) - unsure) : heard
    }

    /// Flushes the tail, waits for every segment, and returns them in order.
    public func finish() async throws -> [SpeechSegment] {
        let work = drain()
        var segments: [SpeechSegment] = []
        for task in work {
            let segment = try await task.value
            if !segment.text.isEmpty { segments.append(segment) }
        }
        return segments
    }

    private func drain() -> [Task<SpeechSegment, Error>] {
        lock.lock()
        defer { lock.unlock() }
        draining = true
        if standingBy { pending = [] }
        if pending.count >= Self.rate / 4 { commit(upTo: pending.count, final: true) }
        (waitingJoin, joined) = (nil, [])
        logLeftCuts("the take ended first")
        partialTask?.cancel()
        partialTask = nil
        return tasks
    }

    public func recordedAudio() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return all
    }

    // MARK: locked helpers

    /// Whole 0.1 s frames, also when audio arrives in shorter pieces (85 ms for 4096 samples at 48 kHz): the floor would
    /// stay at its first value, speech would count as a pause, and a segment would end in mid-word after 8 s.
    private func updateNoiseFloor(_ samples: [Float]) {
        let frame = Self.rate / 10
        unmeasured.append(contentsOf: samples)
        var index = 0
        while index + frame <= unmeasured.count {
            let rms = Self.rms(unmeasured[index..<(index + frame)])
            noiseFloor = min(noiseFloor, max(rms, 1e-4))
            measured += frame
            let level = Self.rms(highPass.filter(unmeasured[index..<(index + frame)])[...])
            levels.append(level)
            if levels.count > 100 { levels.removeFirst() }
            if level >= soundLimit() { lastSound = max(lastSound, measured) }
            if measured == Self.framesToKnowRoom * frame {   // the start was judged without knowing the room: judge it again
                let limit = soundLimit()
                lastSound = max(lastSpotted, ((levels.lastIndex { $0 >= limit } ?? -1) + 1) * frame)
            }
            // Five times the noise at least: room noise that rises a little is not new speech.
            if rms >= max(quietLimit(), min(max(0.006, noiseFloor * 3), noiseFloor * 5)) { newSpeech += frame }
            index += frame
        }
        unmeasured.removeFirst(index)
    }

    /// Loudness above 150 Hz from which a 0.1 s frame may hold speech and is worth the model's work. In silence the model
    /// ran without a break before: 87 % of an M3's GPU. One frame is enough, as a mistake here loses words.
    /// 0.0015: 13 of 72 clips of a quiet room reached it, words mixed into that room from 0.002 on were all found;
    /// 0.0005 without the filter took 37 of the 72 for speech. Steady noise of a louder room does not count.
    /// From noise alone the model writes sentences ("So, I'm going to go to the bathroom.").
    private func soundLimit() -> Float {
        guard levels.count >= Self.framesToKnowRoom else { return 0.0015 }
        return max(0.0015, min(0.006, 1.5 * levels.sorted()[levels.count / 10]))
    }

    /// End of the newest sound that may be speech: loud enough and, with a detector, taken for speech by it.
    private var lastHeard: Int { lastSpeech.map { min($0, lastSound) } ?? lastSound }

    private var hasSound: Bool { lastHeard > pendingStart }

    /// Text to send again without decoding: clients end an utterance on a repeated partial, and take the stream for
    /// dead without any. Nil when it is too early, or while a segment still is on its way.
    private func knownText() -> String? {
        guard total > 0, announced.count == tasks.count,
            Date().timeIntervalSince(max(lastPartial, lastRepeat)) >= Self.partialInterval
        else { return nil }
        lastRepeat = Date()
        return hasSound ? heardText : ""
    }

    private func finishedTexts() -> [String] {
        finished.keys.sorted().compactMap { finished[$0] }.filter { !$0.isEmpty }
    }

    /// Loudness below which audio is a pause. Next to quiet speech the fixed limit would take that speech for one pause,
    /// so there the limit stays well below its loudness. Room noise is not quiet speech: on a MacBook Pro between a
    /// speaker's sentences it reached 0.0013, the speech 0.014 to 0.11.
    private func quietLimit() -> Float {
        let usual = max(0.006, noiseFloor * 3)
        let level = speechLevel()
        guard level >= max(0.002, noiseFloor * 2) else { return usual }   // noise or silence, no speech to compare with
        return min(usual, max((noiseFloor * level).squareRoot(), level * 0.2))
    }

    /// The loudness that a tenth of the 0.1 s frames of the last 8 s exceed.
    private func speechLevel() -> Float {
        let frame = Self.rate / 10
        var levels: [Float] = []
        var end = pending.count
        while end >= frame, levels.count < 80 {
            levels.append(Self.rms(pending[(end - frame)..<end]))
            end -= frame
        }
        guard !levels.isEmpty else { return 0 }
        return levels.sorted()[levels.count * 9 / 10]
    }

    private static func rms(_ slice: ArraySlice<Float>) -> Float {
        guard !slice.isEmpty else { return 0 }
        var sum: Float = 0
        for value in slice { sum += value * value }
        return (sum / Float(slice.count)).squareRoot()
    }

    private func nextCut() -> Int? {
        if pending.count >= maxSegment {
            // Quietest 50 ms frame in the last 8 s of a full `maxSegment` window.
            let frame = Self.rate / 20
            var best = Float.infinity
            var cut = maxSegment
            var start = maxSegment - 8 * Self.rate
            while start + frame <= maxSegment {
                let value = Self.rms(pending[start..<(start + frame)])
                if value < best {
                    best = value
                    cut = start + frame / 2
                }
                start += frame
            }
            return cut
        }
        if pending.count >= pauseMinimum {
            let tail = Self.rate / 2
            if Self.rms(pending[(pending.count - tail)...]) < quietLimit() {
                return !recorded && !hasSound ? pending.count - Self.keptSilence : pending.count
            }
        }
        return nil
    }

    /// Exact zeros mean a dead device or a muted microphone (`DeadCaptureWatch`), or a gate in the audio processing.
    static func longestZeros(_ samples: ArraySlice<Float>) -> Int {
        var longest = 0, run = 0
        for sample in samples {
            run = sample == 0 ? run + 1 : 0
            longest = max(longest, run)
        }
        return longest
    }

    private func commit(upTo cut: Int, final: Bool = false) {
        // A take without any sound is decoded once, in case the microphone is quieter than all of the above.
        let silent = !recorded && !hasSound && (!final || (live ? levels.count >= Self.framesToKnowRoom : !tasks.isEmpty))
        if !recorded {   // numbers only: they tell a cut at a pause from one in mid-speech
            let tail = pending[max(0, cut - Self.rate / 2)..<cut]
            FileHandle.standardError.write(
                Data(
                    String(
                        format: "segment %d: %.2f s, %@; loudness: noise %.4f, speech %.4f, end %.4f, pause below %.4f; the take so far: %.1f s of audio in %.1f s; live texts decoded: %d%@; exact zeros for up to %.2f s\n", tasks.count,
                        Double(cut) / Double(Self.rate), final ? "end of the take" : cut < maxSegment && pending.count < maxSegment ? "at a pause" : "at the length limit",
                        noiseFloor, speechLevel(), Self.rms(tail), quietLimit(),
                        Double(total) / Double(Self.rate), Date().timeIntervalSince(firstAudio ?? Date()), hearings, silent ? "; silent, not decoded" : "",
                        Double(Self.longestZeros(pending[0..<cut])) / Double(Self.rate)
                    ).utf8))
        }
        let audio = Array(pending[0..<cut])
        let known = heardAll(upTo: cut) ? heard?.text : nil
        let before = tasks.last
        heard = nil
        heardText = nil
        hearings = 0
        pending.removeFirst(cut)
        let start = pendingStart
        pendingStart += cut
        segmentStarts.append(start)
        if known == nil { partialTask?.cancel() }
        partialTask = nil
        let index = tasks.count
        let engine = self.engine
        let language = self.language
        let onSegment = self.onSegment
        if silent || (newestWord > start && newestWord <= pendingStart) {
            stopJoining(at: index)
        } else if !final {
            extendJoined(with: audio, index: index)
        } else if !joined.isEmpty {
            openCuts.insert(index)
        }
        if newSpeech > 0 { newestSpoken = index }
        newSpeech = 0
        let onLost = self.onLost
        let droppable = live && !final && !keepsLateSpeech   // the take's last segment is the newest audio: always kept
        tasks.append(
            Task.detached(priority: .userInitiated) { [weak self] in
                let loaded = try await engine.value
                let deadline = droppable ? Date().addingTimeInterval(Self.liveLagBudget) : nil   // from here, so speech during model loading is not dropped for that wait
                if silent || known != nil { _ = try? await before?.value }   // segments are announced in order
                var decoded = silent ? "" : await known?.value
                var failed = false
                if decoded == nil {
                    do {
                        decoded = try await loaded.transcribe(audio, language: language, unlessStaleAt: deadline)
                    } catch where onLost != nil {   // one failed run must not cost the words
                        FileHandle.standardError.write(Data("live: the model failed, trying once more: \(error.localizedDescription)\n".utf8))
                        decoded = try? await loaded.transcribe(audio, language: language)
                        failed = decoded == nil
                    }
                }
                // Late, but nothing was said since (a pause ended the take's last words): dropping it would gain nothing.
                if decoded == nil, !failed, self?.isNewestSpeech(index) == true { decoded = try await loaded.transcribe(audio, language: language) }
                if failed {
                    FileHandle.standardError.write(Data(String(format: "live: lost a %.1f s segment, the model failed twice\n", Double(audio.count) / 16_000).utf8))
                } else if decoded == nil {
                    FileHandle.standardError.write(Data(String(format: "live: dropped a %.1f s segment that waited over %.0f s for the engine\n", Double(audio.count) / 16_000, Self.liveLagBudget).utf8))
                }
                let text = decoded ?? ""
                if decoded == nil { onLost?(start, start + audio.count) }
                self?.recordFinished(index, text)
                let segment = SpeechSegment(startSample: start, endSample: start + audio.count, text: text, index: index)
                onSegment?(segment)
                self?.recordAnnounced(index)
                return segment
            })
    }

    private func isNewestSpeech(_ index: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return newestSpoken <= index
    }

    private func recordAnnounced(_ index: Int) {
        lock.lock()
        announced.insert(index)
        if sent != nil { sent = (finishedTexts().joined(separator: " "), "", Date()) }
        lock.unlock()
        reportDone()
    }

    private func extendJoined(with audio: [Float], index: Int) {
        guard onJoined != nil else { return }
        joined.append((index, audio))
        if joined.count > 1 { openCuts.insert(index) }
        var reason = "newer speech came first"
        var length = joined.reduce(0) { $0 + $1.audio.count }
        while joined.count > 1, length > (joined.count == 2 ? Self.maxPairJoined : Self.maxJoined) {
            if joined.count == 2 { reason = String(format: "%.1f s with the segment before", Double(length) / Double(Self.rate)) }
            length -= joined.removeFirst().audio.count
        }
        if joined.count > 1 { waitingJoin = (joined[0].index, index, joined.flatMap(\.audio)) }
        logLeftCuts(reason)
    }

    /// Tells, without text, why the cuts that no later join can hear stay, each with its full stop.
    private func logLeftCuts(_ reason: String) {
        for cut in openCuts.sorted() {
            if let waiting = waitingJoin, waiting.first < cut, cut <= waiting.last { continue }
            if let first = joined.first?.index, let last = joined.last?.index, first < cut, cut <= last { continue }
            openCuts.remove(cut)
            FileHandle.standardError.write(Data("cut before segment \(cut) stays: \(reason)\n".utf8))
        }
    }

    private func joinFailed(_ cuts: Set<Int>, _ reason: String) {
        lock.lock()
        openCuts.formUnion(cuts)
        logLeftCuts(cuts.contains(notJoined) || cuts.contains(notJoined + 1) ? "a command or silence" : reason)
        lock.unlock()
    }

    /// Text on both sides of this segment belongs to different messages or thoughts.
    private func stopJoining(at index: Int) {
        guard index > notJoined else { return }
        notJoined = index
        joined.removeAll { $0.index <= index }
        if let waiting = waitingJoin, waiting.first <= index, index <= waiting.last { waitingJoin = nil }
        logLeftCuts("a command or silence")
    }

    /// The model ends every segment with a full stop, also where the speaker only paused to think: at 17 of 18 such
    /// pauses, and at 3 of 17 when it heard both sides as one recording (AMI meetings, 2026-12-24).
    /// Waits until each of the segments was announced with its own text.
    private func startJoin() {
        guard let onJoined, !joining, let join = waitingJoin, newSpeech >= Self.speechBeforeJoin,
            (join.first...join.last).allSatisfy({ announced.contains($0) })
        else { return }
        waitingJoin = nil
        joining = true
        let cuts = openCuts.filter { join.first < $0 && $0 <= join.last }
        openCuts.subtract(cuts)
        let engine = self.engine
        let language = self.language
        let wanted: @Sendable () -> Bool = { [weak self] in self?.isDraining == false }
        Task.detached(priority: .utility) { [weak self] in
            defer { self?.joinEnded() }
            let text = try? await engine.value.transcribeInTurns(join.audio, language: language, wanted: wanted)
            guard let text, !text.isEmpty, wanted() else {
                self?.joinFailed(cuts, wanted() ? "the model gave no text" : "the take ended first")
                return
            }
            guard let joined = self?.goOn(with: JoinedSegments(first: join.first, last: join.last, text: text)) else {
                self?.joinFailed(cuts, "the hearings do not fit together")
                return
            }
            onJoined(joined)
        }
    }

    /// `join` behind the text joined before, when they share segments. Nil when the new hearing fits neither the segments' own
    /// texts nor the text before; the next join then starts anew.
    private func goOn(with join: JoinedSegments) -> JoinedSegments? {
        lock.lock()
        defer { lock.unlock() }
        let before = joinedText
        joinedText = nil
        let own = { (segments: ClosedRange<Int>) -> String in segments.compactMap { self.finished[$0] }.joined(separator: " ") }
        guard !(join.first...join.last).contains(notJoined), hearingsAgree(own(join.first...join.last), join.text) else { return nil }
        joinedText = join
        if let before, before.first < join.first, before.last >= join.first {
            joinedText = splicedText(before.text, join.text, shared: HeardWords(own(join.first...before.last)).bare.count).map {
                JoinedSegments(first: before.first, last: join.last, text: $0)
            }
        }
        return joinedText
    }

    private func joinEnded() {
        lock.lock()
        joining = false
        lock.unlock()
    }

    private var isDraining: Bool {
        lock.lock()
        defer { lock.unlock() }
        return draining
    }

    private func recordFinished(_ index: Int, _ text: String) {
        lock.lock()
        finished[index] = text
        lock.unlock()
    }

    private func startPartial() {
        lastPartial = Date()
        partialNumber += 1
        let number = partialNumber
        let snapshot = pending
        let done = finishedTexts()
        let reach = (end: pendingStart + snapshot.count, segments: tasks.count)
        heardText = nil
        hearings += 1
        let engine = self.engine
        let language = self.language
        let callback = onPartial
        let tailCallback = onTail
        let task = Task<String?, Never>.detached(priority: .utility) { [weak self] in
            var result: String?
            defer { self?.partialFinished(number, result, reach) }
            let deadline = Date().addingTimeInterval(Self.partialInterval)   // a partial that waited longer is stale
            guard !Task.isCancelled, let text = try? await engine.value.transcribe(snapshot, language: language, unlessStaleAt: deadline),
                !Task.isCancelled
            else { return nil }
            let all = (done + [text]).joined(separator: " ")
            self?.recordSent(all, tail: text)
            callback?(all)
            tailCallback?(text)
            result = text
            return text
        }
        partialTask = task
        heard = (snapshot.count, task)
    }

    private func recordSent(_ text: String, tail: String) {
        lock.lock()
        sent = (text, tail, Date())
        lock.unlock()
    }

    private func partialFinished(_ number: Int, _ text: String?, _ reach: (end: Int, segments: Int)) {
        lock.lock()
        if text != nil, reach.end > liveText.end { liveText = reach }
        if number == partialNumber {   // a cut may have started a newer one
            partialTask = nil
            if heard != nil { heardText = text }
        }
        partialEnded = Date()
        lock.unlock()
        if text != nil { reportDone() }
    }

    /// The newest partial heard all sound before `cut` and a little silence after it.
    private func heardAll(upTo cut: Int) -> Bool {
        guard let heard, heard.count <= cut else { return false }
        return pendingStart + heard.count >= lastHeard + Self.heardPause
    }

    /// Only a pause in this part of `pending`, in each 0.1 s of it.
    private func isQuiet(from start: Int) -> Bool {
        let end = pending.count
        guard start >= 0, start < end else { return false }
        let limit = quietLimit()
        return stride(from: start, to: end, by: Self.rate / 10).allSatisfy { Self.rms(pending[$0..<min(end, $0 + Self.rate / 10)]) < limit }
    }
}

/// Second-order Butterworth high-pass that keeps its state from one piece of audio to the next.
struct HighPass {
    private let b0, b1, a1, a2: Float
    private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    init(cutoff: Double, rate: Double) {
        let w = 2 * Double.pi * cutoff / rate
        let alpha = sin(w) / 2.0.squareRoot()
        let a0 = 1 + alpha
        b0 = Float((1 + cos(w)) / 2 / a0)
        b1 = Float(-(1 + cos(w)) / a0)
        a1 = Float(-2 * cos(w) / a0)
        a2 = Float((1 - alpha) / a0)
    }

    mutating func filter(_ samples: ArraySlice<Float>) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(samples.count)
        for x in samples {
            let y = b0 * (x + x2) + b1 * x1 - a1 * y1 - a2 * y2
            (x2, x1, y2, y1) = (x1, x, y1, y)
            out.append(y)
        }
        return out
    }
}

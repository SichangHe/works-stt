@preconcurrency import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation

public enum AudioInput: Sendable {
    /// `echoCancellation`: Apple's voice processing, which subtracts what the Mac plays. Turning it on costs about
    /// 2 s per start (measured on a MacBook Pro, Dec 2026), so only the long-running `record` used by hands-free
    /// control asks for it; hotkey takes start in well under 0.2 s without it.
    /// `device`: record from the device of this name while it is connected, else from the default input.
    case microphone(echoCancellation: Bool, device: String? = nil)
    case file(path: String, speed: Double)
}

public struct DictationResult: Sendable {
    public let document: TranscriptDocument
    /// The document before merging lines: one piece per segment or speaker turn.
    public let pieces: [TranscriptLine]
    public let speechSeconds: Double
    /// Time from the last captured sample to the final text.
    public let finalizeSeconds: Double
}

/// One dictation take: capture, 16 kHz conversion, streaming transcription, optional diarization.
/// The capture consumer only copies audio (and feeds the keyword spotter, about 2% of a core), so recording is never blocked by inference.
/// Cost while it runs, with the 1.7B model on an M3 (v0.12.14, real use): the GPU 13% of the time in silence and roughly a third in speech, and
/// about a third of one CPU core. In standby about 6% of one core (virtual Mac, v0.12.17, sound from a file). `diarizer` adds about 1.3 GB of memory.
public final class DictationTake: @unchecked Sendable {
    private let engine: Task<any Qwen3Engine, Error>
    private let session: Qwen3Session
    /// Subscription to the shared microphone capture; nil for a file input.
    private let microphone: UUID?
    private let consumer: Task<Void, Error>
    private let diarization: BackgroundStreamWorker<[Float], [SpeakerSpan]>?
    private let language: String?
    private let canStandBy: Bool
    private let noModel: Bool
    private let onMode: (@Sendable (String, Double) -> Void)?

    /// `dropsLateSpeech`: for the endless hands-free stream, where hearing the newest command matters more than
    /// a complete transcript. A hotkey take keeps every word, however late.
    /// `noModel`: standby that never ends, and `engine` is never used: only the spotter, the speech detector and the pipe run.
    public init(
        input: AudioInput,
        engine: Task<any Qwen3Engine, Error>,
        diarizer: Task<DiarizerModels, Error>?,
        language: String?,
        dropsLateSpeech: Bool,
        onPartial: (@Sendable (String) -> Void)?,
        onTail: (@Sendable (String) -> Void)? = nil,
        onPieces: (@Sendable ([TranscriptLine]) -> Void)? = nil,
        keywords: KeywordDetector? = nil,
        onKeyword: (@Sendable (KeywordHit) -> Void)? = nil,
        onCommit: (@Sendable (SpeechSegment) -> Void)? = nil,
        onJoined: (@Sendable (JoinedSegments) -> Void)? = nil,
        standby: [String]? = nil,
        noModel: Bool = false,
        speech: SpeechDetector? = nil,
        gate: SpeechDetector? = nil,
        reportsDevice: Bool = false,
        audioPipe: AudioPipe? = nil,
        onMode: (@Sendable (String, Double) -> Void)? = nil
    ) throws {
        self.engine = engine
        self.language = language
        self.noModel = noModel
        let live: LiveLabels? = onPieces == nil ? nil : LiveLabels(diarized: diarizer != nil, publish: onPieces!)
        var onSegment: (@Sendable (SpeechSegment) -> Void)? = nil
        if let labels = live { onSegment = { segment in labels.add(segment) } }
        if let commit = onCommit {
            let labelled = onSegment
            onSegment = { segment in labelled?(segment); commit(segment) }
        }
        var onDone: (@Sendable (Int) -> Void)?
        if standby != nil, !noModel, let onMode { onDone = { onMode("done:", Double($0) / 16_000) } }
        var onLost: (@Sendable (Int, Int) -> Void)?
        if standby != nil, let onMode {
            onLost = { first, end in onMode("lost: \(String(format: "%.3f", Double(first) / 16_000))", Double(end) / 16_000) }
        }
        session = Qwen3Session(
            engine: engine, language: language, keepAudio: diarizer != nil, live: dropsLateSpeech,
            standby: noModel || (standby != nil && keywords != nil), onPartial: onPartial,
            onTail: onTail, onSegment: onSegment, onJoined: onJoined,
            onDone: onDone, onLost: onLost)
        var micSamples: AsyncThrowingStream<[Float], Error>?
        var fileBuffers: AsyncThrowingStream<AVAudioPCMBuffer, Error>?
        switch input {
        case .microphone(let echoCancellation, let device):
            var onDevice: (@Sendable (String) -> Void)?
            if reportsDevice, let onMode {
                onDevice = { [session] name in onMode("mic: \(name)", Double(session.samplesReceived) / 16_000) }
            }
            let subscription = try MicrophoneHub.shared.subscribe(
                echoCancellation: echoCancellation, deviceName: device, onDevice: onDevice)
            microphone = subscription.id
            micSamples = subscription.samples
        case .file(let path, let speed):
            microphone = nil
            fileBuffers = try AudioFileBufferReader.stream(path: path, speed: speed)
        }
        let worker = diarizer.map { models in
            BackgroundStreamWorker<[Float], [SpeakerSpan]>(
                capacity: 360, overflowError: RecorderError.diarizationOverrun
            ) { chunks in
                let incremental = IncrementalDiarizer(models: try await models.value)
                for try await chunk in chunks {
                    try incremental.process(chunk)
                    live?.setSpans(incremental.spans, coveredSeconds: Double(incremental.processedSamples) / 16_000)
                }
                return incremental.spans
            }
        }
        diarization = worker
        canStandBy = noModel || (standby != nil && keywords != nil)   // without a spotter nothing could wake the model
        self.onMode = onMode
        if standby != nil { onMode?(canStandBy ? "mode: standby" : "mode: live", 0) }
        if standby != nil, !canStandBy { session.reportDone() }
        let watchesSpeech = canStandBy
        let fromFile = fileBuffers != nil
        let session = self.session
        consumer = Task { [micSamples, fileBuffers, speech, gate] in
            var chunker = DiarizationChunker()
            var stretch = SpeechStretch()   // until the detector's model is downloaded
            var liveSamples = 0
            var toldStart = false
            defer { audioPipe?.finish() }
            func take(_ samples: [Float]) {
                audioPipe?.send(samples)
                if let gate {   // before the audio, so that a cut in it knows
                    gate.feed(samples)
                    session.detectorSays(speaking: gate.speaking, next: samples.count)
                }
                session.append(samples)
                if let keywords, let onKeyword {
                    for hit in keywords.feed(samples) {
                        let at = Int(hit.seconds * 16_000)
                        let start = standby?.contains(hit.word) == true ? session.wake(at: at) : nil
                        session.wordSpotted(at: at)
                        onKeyword(hit)
                        if let start {
                            onMode?("mode: live", Double(start) / 16_000)
                            session.reportDone()
                        }
                    }
                }
                session.settle()
                if watchesSpeech {   // a client that forgot `standby` would let the model run on unseen
                    let before = liveSamples / (300 * 16_000)
                    liveSamples = session.isStandingBy ? 0 : liveSamples + samples.count
                    if liveSamples / (300 * 16_000) > before { DictationService.log("live for \(liveSamples / 16_000 / 60) min, not asked to stand by") }
                }
                if watchesSpeech, let started = speech == nil ? stretch.feed(samples) : speech?.feed(samples), session.isStandingBy {
                    // Without echo cancellation the Mac's own reading voice is speech too: 23 of 23 prompts, with it 0 of 24.
                    if fromFile || MicrophoneHub.shared.echoCancelled || (toldStart && !started) {
                        onMode?(started ? "speech: start" : "speech: end", Double(session.samplesReceived) / 16_000)
                        toldStart = started
                    }
                }
                if let worker {
                    for chunk in chunker.append(samples) { _ = worker.send(chunk) }
                }
            }
            if let micSamples {
                do {
                    for try await samples in micSamples { take(samples) }
                } catch RecorderError.captureOverrun {
                    // Keep what was captured: failing here would lose the whole take.
                    MicrophoneCapture.log("\(RecorderError.captureOverrun.localizedDescription); the take ends with the audio so far")
                }
            } else if let fileBuffers {
                let converter = AudioConverter()
                for try await buffer in fileBuffers { take(try converter.resampleBuffer(buffer)) }
            }
            if let worker, let tail = chunker.finish() { _ = worker.send(tail) }
        }
    }

    /// A mode was opened by hand, or none is open any more.
    func set(_ command: StandbyCommand) {
        if noModel { return }
        defer { session.reportDone() }
        guard canStandBy else {
            onMode?("mode: live", Double(session.samplesReceived) / 16_000)
            return
        }
        switch command {
        case .live:
            let start = session.wake(at: nil)
            onMode?("mode: live", Double(start ?? session.samplesReceived) / 16_000)
        case .standby(let seconds):
            let from = session.standBy(after: Int(seconds * 16_000))
            onMode?(session.isStandingBy ? "mode: standby" : "mode: live", Double(from ?? session.samplesReceived) / 16_000)
        }
    }

    /// Completes when the input has ended: a file fully consumed, or a microphone capture that stopped (also by `stop`).
    public func waitForInputEnd() async throws { try await consumer.value }

    public func stop() async throws -> DictationResult {
        if let microphone { MicrophoneHub.shared.unsubscribe(microphone) }
        try await consumer.value
        let ended = Date()
        let speech = Double(session.samplesReceived) / 16_000
        let segments = try await session.finish()
        let document: TranscriptDocument
        let pieces: [TranscriptLine]
        if let diarization {
            let spans = try await diarization.finish()
            pieces = try await SpeakerLabeler.pieces(
                segments: segments, spans: spans, audio: session.recordedAudio(),
                engine: try await engine.value, language: language)
            document = SpeakerLabeler.document(pieces: pieces)
        } else {
            pieces = segments.map { TranscriptLine(segment: $0, speaker: "") }
            document = TranscriptDocument(text: segments.map(\.text).joined(separator: " "))
        }
        return DictationResult(
            document: document, pieces: pieces, speechSeconds: speech, finalizeSeconds: Date().timeIntervalSince(ended))
    }
}

/// Labels each finished segment while recording, from the diarizer spans seen so far, and publishes
/// the whole list on every change.
final class LiveLabels: @unchecked Sendable {
    private let lock = NSLock()
    private let diarized: Bool
    private let publish: @Sendable ([TranscriptLine]) -> Void
    private var segments: [SpeechSegment] = []
    private var spans: [SpeakerSpan] = []
    private var covered = 0.0

    init(diarized: Bool, publish: @escaping @Sendable ([TranscriptLine]) -> Void) {
        self.diarized = diarized
        self.publish = publish
    }

    func add(_ segment: SpeechSegment) {
        lock.lock()
        segments.append(segment)
        segments.sort { $0.startSample < $1.startSample }
        // Published under the lock so updates arrive in order.
        publish(labeled())
        lock.unlock()
    }

    func setSpans(_ spans: [SpeakerSpan], coveredSeconds: Double) {
        lock.lock()
        self.spans = spans
        covered = coveredSeconds
        // Published under the lock so updates arrive in order.
        publish(labeled())
        lock.unlock()
    }

    private func labeled() -> [TranscriptLine] {
        segments.filter { !$0.text.isEmpty }.map { segment in
            let speaker = diarized
                ? SpeakerLabeler.liveSpeaker(for: segment, spans: spans, coveredSeconds: covered) : ""
            return TranscriptLine(segment: segment, speaker: speaker)
        }
    }
}

public enum Qwen3Runtime {
    /// Loads the model, once per process: 2.5 GB of memory for 1.7B and 1.1 GB for 0.6B until the process ends, up to 4.1 and 2.4 GB at
    /// times (MLX, virtual Mac). The first call ever also downloads the model.
    public static func engineTask(variant: Qwen3Variant, compute: ComputePolicy) -> Task<any Qwen3Engine, Error> {
        Task.detached(priority: .userInitiated) {
            if Qwen3Backend.current == .coreml, #available(macOS 15.0, *) {
                return try await CoreMLEngine.load(variant: variant, compute: compute)
            }
            return try await MLXEngine.load(variant: variant)
        }
    }

    public static func diarizerTask(compute: ComputePolicy) -> Task<DiarizerModels, Error> {
        Task.detached(priority: .userInitiated) {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = compute.mlComputeUnits
            return try await DiarizerModels.downloadIfNeeded(configuration: configuration)
        }
    }

    /// A short recording nobody waits for: every other job of the engine goes first, at every step of the decode.
    public static func transcribeInTurns(
        path: String, engineTask: Task<any Qwen3Engine, Error>, language: String?, wanted: @escaping @Sendable () -> Bool
    ) async throws -> TranscriptDocument {
        guard FileManager.default.fileExists(atPath: path) else { throw TranscriberError.fileMissing(path) }
        let started = Date()
        let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: path))
        guard samples.count <= 30 * 16_000 else { throw ControlError.serverFailed("--background takes up to 30 s of audio") }
        guard let text = try await engineTask.value.transcribeInTurns(samples, language: language, wanted: wanted) else {
            throw ControlError.serverFailed("--background needs the MLX engine (\(Qwen3Backend.current.rawValue) runs), or the command was stopped")
        }
        return TranscriptDocument(text: text, processingSeconds: Date().timeIntervalSince(started))
    }

    /// Offline path for files: the same segmenter, run as fast as the model allows. It keeps the GPU busy until it ends, and holds the
    /// whole file in memory as 16 kHz floats (230 MB per hour).
    public static func transcribeFile(
        path: String, engineTask: Task<any Qwen3Engine, Error>,
        diarizer: DiarizerModels?, language: String?
    ) async throws -> TranscriptDocument {
        let engine = try await engineTask.value
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else {
            throw TranscriberError.fileMissing(path)
        }
        let started = Date()
        let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: expanded))
        let session = Qwen3Session(engine: engineTask, language: language, keepAudio: false, recorded: true)
        var index = 0
        while index < samples.count {
            let end = min(samples.count, index + 16_000)
            session.append(Array(samples[index..<end]))
            index = end
        }
        let segments = try await session.finish()
        var document: TranscriptDocument
        if let diarizer {
            let manager = DiarizerManager()
            manager.initialize(models: diarizer)
            let result = try manager.performCompleteDiarization(samples)
            let spans = result.segments.map {
                SpeakerSpan(
                    speaker: $0.speakerId, startSeconds: Double($0.startTimeSeconds),
                    endSeconds: Double($0.endTimeSeconds), quality: $0.qualityScore)
            }
            document = try await SpeakerLabeler.document(
                segments: segments, spans: spans, audio: samples, engine: engine, language: language)
        } else {
            document = TranscriptDocument(text: segments.map(\.text).joined(separator: " "))
        }
        document = TranscriptDocument(
            text: document.text, lines: document.lines, processingSeconds: Date().timeIntervalSince(started))
        return document
    }
}

import FluidAudio
import Foundation

/// State machine behind `wstt serve`. Starting a take never waits for an earlier take's
/// transcription: `stop` clears the active take before it awaits any model work.
public actor DictationService {
    private let options: ServeOptions
    /// The large model; nil until something needs it when the server started with `--no-model`, and again after `releaseIdleModel`.
    private var engine: Task<any Qwen3Engine, Error>?
    /// Work that uses the large model now, besides `take`.
    private var modelJobs = 0
    private var lastModelUse = Date()
    private var diarizer: Task<DiarizerModels, Error>?
    private var take: DictationTake?
    /// The server exits after this long with no recording and no command, to free memory and the models.
    static let idleExitSeconds: TimeInterval = 600
    /// The large model leaves memory after this long without use, while other work keeps the server running.
    static let modelIdleSeconds = ProcessInfo.processInfo.environment["WSTT_MODEL_IDLE"].flatMap(TimeInterval.init) ?? 600
    private var lastActivity = Date()
    /// `transcribe`/`record` jobs from other wstt commands now running here.
    private var jobs = 0

    public init(options: ServeOptions) {
        self.options = options
        engine = options.loadsModelLater ? nil : Self.loadEngine(options.model)
        diarizer = options.model.diarize ? Qwen3Runtime.diarizerTask(compute: options.model.compute) : nil
        Task.detached { [self] in
            while true {
                try? await Task.sleep(for: .seconds(30))
                await self.exitIfIdle()
                if MicrophoneCapture.audioIsStuck { await self.restartIfFree() }
                await self.releaseIdleModel()
            }
        }
    }

    /// Starts loading the large model and warms it up. Costs 2.5 GB of memory (1.7B) until the model is released.
    private static func loadEngine(_ model: ModelOptions) -> Task<any Qwen3Engine, Error> {
        let engine = Qwen3Runtime.engineTask(variant: model.variant, compute: model.compute)
        Task.detached {
            let started = Date()
            do {
                _ = try await engine.value.transcribe([Float](repeating: 0, count: 16_000))
                Self.log("models ready in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            } catch {
                Self.log("model load failed: \(error.localizedDescription)")
            }
        }
        return engine
    }

    private func engineTask() -> Task<any Qwen3Engine, Error> {
        lastModelUse = Date()
        if let engine { return engine }
        Self.log("loading the model")
        let task = Self.loadEngine(options.model)
        engine = task
        return task
    }

    private func modelJobStarted() { modelJobs += 1; lastModelUse = Date() }
    private func modelJobEnded() { modelJobs -= 1; lastModelUse = Date() }

    /// A `record --no-model` take can keep the server alive for hours: one hotkey take must not leave the model in memory that long.
    private func releaseIdleModel() async {
        guard let old = engine, take == nil, modelJobs == 0, jobs > 0,
            Date().timeIntervalSince(lastModelUse) >= Self.modelIdleSeconds
        else { return }
        engine = nil   // before any wait: a take that starts now loads its own
        Self.log("the model was not used for \(Int(Self.modelIdleSeconds)) s; releasing it")
        if let loaded = try? await old.value { await loaded.unload() }
    }

    /// macOS's echo cancellation once stayed blocked in a process for good, so that no take could start. The next command starts a
    /// fresh server.
    private func restartIfFree() {
        guard take == nil, jobs == 0, modelJobs == 0 else { return }
        Self.log("macOS audio is stuck in this process; exiting, the next command starts a new server")
        leaveProcess(1)
    }

    private func exitIfIdle() {
        guard take == nil, jobs == 0, Date().timeIntervalSince(lastActivity) >= Self.idleExitSeconds else { return }
        Self.log("idle for \(Int(Self.idleExitSeconds)) s; exiting")
        leaveProcess(0)
    }

    static func log(_ message: String) {
        FileHandle.standardError.write(Data("[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n".utf8))
    }

    public func handle(_ verb: ControlVerb) async -> String {
        lastActivity = Date()
        defer { lastActivity = Date() }
        do {
            switch verb {
            case .toggle: return take == nil ? try await start() : try await stop()
            case .start: return take == nil ? try await start() : "already recording"
            case .stop: return take == nil ? "not recording" : try await stop()
            case .status: return take == nil ? "idle" : "recording"
            case .quit:
                Task.detached {
                    try? await Task.sleep(for: .milliseconds(200))
                    leaveProcess(0)
                }
                return "bye"
            }
        } catch {
            Self.log("error: \(error.localizedDescription)")
            if error is MicrophoneCapture.Stuck { Task { try? await Task.sleep(for: .milliseconds(200)); restartIfFree() } }
            return "ERR \(error.localizedDescription)"
        }
    }

    private func start() async throws -> String {
        let began = Date()
        let input: AudioInput
        if let fake = ProcessInfo.processInfo.environment["WSTT_FAKE_MIC"] {
            let speed = Double(ProcessInfo.processInfo.environment["WSTT_FAKE_MIC_SPEED"] ?? "") ?? 1
            input = .file(path: fake, speed: speed)
        } else {
            try await MicrophonePermission.require()
            input = .microphone(echoCancellation: false)
        }
        // Not `self.diarizer`: a `--diarize` job leaves its model there, and every later hotkey take got speaker labels.
        let speakers = options.model.diarize ? diarizerTask() : nil
        take = try DictationTake(
            input: input, engine: engineTask(), diarizer: speakers, language: options.model.language, dropsLateSpeech: false,
            onPartial: { text in
                Self.log("partial: \(text)")
                PartialWindow.update(text)
            },
            gate: speechDetector(threshold: 0.3, shortest: 0.05))
        PartialWindow.update("")
        Self.log(String(format: "recording started %.0f ms after the command", Date().timeIntervalSince(began) * 1000))
        Earcon.start.play()
        return "recording"
    }

    private func stop() async throws -> String {
        guard let active = take else { return "not recording" }
        take = nil
        modelJobStarted()
        defer { modelJobEnded() }
        defer { PartialWindow.update(nil) }
        let result = try await active.stop()
        Self.log(
            String(
                format: "speech_seconds=%.1f finalize_seconds=%.3f", result.speechSeconds, result.finalizeSeconds))
        try ResultWriter.write(result.document, options: options.output)
        Earcon.end.play()
        return result.document.rendered
    }

    private func diarizerTask() -> Task<DiarizerModels, Error> {
        if let diarizer { return diarizer }
        let task = Qwen3Runtime.diarizerTask(compute: options.model.compute)
        diarizer = task
        return task
    }

    /// The keyword spotter for one take, or `nil` when off or the model is not installed yet; then it downloads in the
    /// background for the next take, so a first recording never waits for it and never fails because of it.
    private func keywordDetector(_ settings: KeywordSettings?) -> KeywordDetector? {
        guard let settings else { return nil }
        guard let model = KeywordAssets.cached() else {
            Self.log("keyword model not installed; downloading it for the next take")
            Task.detached {
                do { _ = try await KeywordAssets.ensure() } catch { Self.log("keyword model download failed: \(error.localizedDescription)") }
            }
            return nil
        }
        do {
            return try KeywordDetector(model: model, settings: settings)
        } catch {
            Self.log("keyword spotting off for this take: \(error.localizedDescription)")
            return nil
        }
    }

    /// A speech detector for one take, or `nil` until its model is there: then loudness decides.
    private func speechDetector(threshold: Float = 0.5, shortest: Float = 0.1) -> SpeechDetector? {
        guard let path = SpeechAssets.cached() else {
            Self.log("speech detector not installed; downloading it for the next take, loudness decides in this one")
            Task.detached {
                do { try await SpeechAssets.ensure() } catch { Self.log("speech detector download failed: \(error.localizedDescription)") }
            }
            return nil
        }
        do {
            return try SpeechDetector(modelPath: path, threshold: threshold, shortest: shortest)
        } catch {
            Self.log("loudness decides what is speech in this take: \(error.localizedDescription)")
            return nil
        }
    }

    private func jobStarted() { jobs += 1; lastActivity = Date() }
    private func jobEnded() { jobs -= 1; lastActivity = Date() }

    /// Runs a `transcribe` or `record` job for another wstt command on this server's models.
    public nonisolated func job(_ body: Data, fd: Int32) async {
        let connection = JobConnection(fd: fd)
        var stuck = false
        await jobStarted()
        do {
            let request = try JSONDecoder().decode(JobRequest.self, from: body)
            let result = try await run(request, connection: connection)
            connection.send("D", result)
        } catch {
            Self.log("job error: \(error.localizedDescription)")
            connection.send("E", JobText(text: error.localizedDescription))
            stuck = error is MicrophoneCapture.Stuck
        }
        await jobEnded()
        if stuck || MicrophoneCapture.audioIsStuck { await restartIfFree() }
    }

    private func run(_ request: JobRequest, connection: JobConnection) async throws -> JobResult {
        let model = options.model
        let noModel = request.kind == .record && request.noModel == true
        guard noModel || request.variant == model.variant.rawValue && request.compute == model.compute.rawValue else {
            throw ControlError.serverFailed(
                "wstt serve runs --model \(model.variant.rawValue) --compute \(model.compute.rawValue); "
                    + "use those, or `wstt quit` first so it restarts with yours")
        }
        let diarizer = request.diarize ? diarizerTask() : nil
        let engine = noModel ? Task<any Qwen3Engine, Error> { throw ControlError.serverFailed("this take runs without the model") } : engineTask()
        if !noModel { modelJobStarted() }
        defer { if !noModel { modelJobEnded() } }
        switch request.kind {
        case .transcribe:
            let models = try await diarizer?.value
            var documents: [TranscriptDocument] = []
            if request.background == true {
                // One after the other: files that take turns with each other would all be in memory at once.
                for path in request.paths {
                    documents.append(
                        try await Qwen3Runtime.transcribeInTurns(
                            path: path, engineTask: engine, language: request.language, wanted: { connection.isOpen }))
                }
            } else {
                documents = try await ConcurrentProcessor.map(request.paths) { path in
                    try await Qwen3Runtime.transcribeFile(
                        path: path, engineTask: engine, diarizer: models, language: request.language)
                }
            }
            var result = JobResult()
            result.files = zip(request.paths, documents).map {
                JobFile(path: $0, rendered: $1.rendered, seconds: $1.processingSeconds)
            }
            return result
        case .record:
            let input: AudioInput
            if let path = request.input {
                input = .file(path: path, speed: request.speed)
            } else {
                try await MicrophonePermission.require()
                input = .microphone(echoCancellation: true, device: request.device?.isEmpty == false ? request.device : nil)
            }
            if noModel, request.keywords != nil { _ = try await KeywordAssets.ensure() }   // without the spotter such a take is useless
            var onJoined: (@Sendable (JoinedSegments) -> Void)?
            if request.join == true {
                onJoined = { joined in connection.send("J", JoinedEvent(first: joined.first, last: joined.last, text: joined.text)) }
            }
            // P: whole partial text; T: unfinished segment; L: finished segments labeled so far; K: keyword heard; S: a segment committed (final, with its index); J: segments heard again as one.
            let take = try DictationTake(
                input: input, engine: engine, diarizer: diarizer, language: request.language, dropsLateSpeech: true,
                onPartial: { connection.send("P", JobText(text: $0)) },
                onTail: { connection.send("T", JobText(text: $0)) },
                onPieces: { connection.send("L", $0) },
                keywords: keywordDetector(request.keywords),
                onKeyword: { connection.send("K", $0) },
                onCommit: { connection.send("S", SegmentEvent(index: $0.index, start: $0.startSeconds, text: $0.text)) },
                onJoined: onJoined, standby: noModel ? [] : request.standby, noModel: noModel,
                speech: noModel || request.standby != nil ? speechDetector() : nil, gate: noModel ? nil : speechDetector(threshold: 0.3, shortest: 0.05),
                reportsDevice: request.device != nil, audioPipe: request.audioTo.map(AudioPipe.init(path:)),
                onMode: { connection.send("M", ModeEvent(event: $0, seconds: $1)) })
            // Stop when the client sends an empty line or disconnects, or when the input ends by itself: a file, or a lost
            // microphone, where a take left open would seem to listen but hear nothing.
            let (signal, trigger) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            Thread.detachNewThread {
                var line: [UInt8] = []
                var byte: UInt8 = 0
                while read(connection.fd, &byte, 1) == 1 {
                    if byte != 10 {
                        line.append(byte)
                        if line.count > 100 { break }
                        continue
                    }
                    guard let command = StandbyCommand(String(decoding: line, as: UTF8.self)) else { break }
                    take.set(command)
                    line = []
                }
                trigger.yield()
            }
            let inputEnd = Task {
                try? await take.waitForInputEnd()
                trigger.yield()
            }
            for await _ in signal { break }
            inputEnd.cancel()
            let finished = try await take.stop()
            var result = JobResult()
            result.pieces = finished.pieces
            result.rendered = finished.document.rendered
            result.speechSeconds = finished.speechSeconds
            result.finalizeSeconds = finished.finalizeSeconds
            return result
        }
    }


}

@preconcurrency import AVFoundation
import CoreAudio
import Darwin
import FluidAudio
import Foundation

/// The running microphone. It follows the input device: a new default input, a named device that comes or goes, new
/// device settings, and a capture that delivers nothing all open a fresh engine in the same take, so its samples go on.
public final class MicrophoneCapture: @unchecked Sendable {
    private static let bufferedFrames = 64
    private static let tick = 0.5
    private static let giveUpSeconds = 60.0
    private let buffers = BoundedAsyncStream<AVAudioPCMBuffer>(
        capacity: bufferedFrames,
        overflowError: RecorderError.captureOverrun
    )
    private let wantsVoiceProcessing: Bool
    private let deviceName: String?
    private let onDevice: @Sendable (String) -> Void

    // Everything below belongs to `queue`, except `heard`, which the audio thread writes under its lock.
    private let queue = DispatchQueue(label: "wstt.microphone", qos: .userInitiated)
    // The hub calls `stop` with its lock held and takes that lock in `onDevice`, so `onDevice` never runs on `queue`.
    private let reports = DispatchQueue(label: "wstt.microphone.reports")
    // Released when closed: macOS keeps the microphone indicator on while an engine that used the input node exists.
    private var engine: AVAudioEngine?
    private var opened: AudioDeviceID?
    private var openedFormat: AVAudioFormat?
    private var observer: NSObjectProtocol?
    private var timer: DispatchSourceTimer?
    private var stopped = false
    /// Off after voice processing failed on this device (it does not work with every Bluetooth headset).
    private var useVoiceProcessing: Bool
    private var watch = DeadCaptureWatch()
    private var failingSince: Double?
    private var nextTry = 0.0
    private var gapFrom: Double?

    private struct Heard { var echoCancelled = false; var last = 0.0; var sound = false; var any = false; var started = false; var gapFrom: Double? }
    private let heardLock = NSLock()
    private var heard = Heard()

    /// `WSTT_NO_AEC=1` turns echo cancellation off even where it is asked for.
    public static var echoCancellationAllowed: Bool { ProcessInfo.processInfo.environment["WSTT_NO_AEC"] == nil }

    /// `deviceName`: record from this device while it is connected, else from the default input.
    /// `onDevice` gets the device's name at the start and after each change.
    public init(echoCancellation: Bool, deviceName: String? = nil, onDevice: @escaping @Sendable (String) -> Void = { _ in }) {
        wantsVoiceProcessing = echoCancellation && Self.echoCancellationAllowed
        useVoiceProcessing = wantsVoiceProcessing
        self.deviceName = deviceName
        self.onDevice = onDevice
    }

    /// Whether echo cancellation runs now: it is not always asked for, and macOS can refuse it.
    var echoCancelled: Bool {
        heardLock.lock()
        defer { heardLock.unlock() }
        return heard.echoCancelled
    }

    static func log(_ message: String) {
        FileHandle.standardError.write(Data("[\(ISO8601DateFormatter().string(from: Date()))] microphone: \(message)\n".utf8))
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    /// With echo cancellation, the input node is Apple's voice-processing I/O, which subtracts what the Mac plays.
    /// It may deliver several channels; channel 0 is the processed microphone.
    public func start() throws -> AsyncThrowingStream<AVAudioPCMBuffer, Error> {
        try queue.sync {
            do {
                try open()
            } catch {
                close()
                buffers.finish()
                throw error
            }
            // Asked twice a second instead of listening for notices: it also finds a device that stopped without one.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.tick, repeating: Self.tick)
            timer.setEventHandler { [weak self] in self?.check() }
            timer.resume()
            self.timer = timer
        }
        return buffers.stream
    }

    /// Does not wait: the hub calls it with its lock held, and closing a device can take long when macOS is changing it.
    public func stop() {
        buffers.finish()
        queue.async { [self] in end() }
    }

    private func end() {
        stopped = true
        timer?.cancel()
        timer = nil
        close()
        buffers.finish()
    }

    private func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let engine {
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
            engine.reset()
        }
        engine = nil
    }

    private func check() {
        guard !stopped else { return }
        let now = Self.now
        guard engine != nil else {
            // The takes' clock and their silence rules run on samples, so the time without a device is silence.
            if let from = gapFrom, let silence = Self.silence(seconds: now - from) { _ = buffers.yield(silence) }
            gapFrom = now
            if now >= nextTry { reopen(nil) }
            return
        }
        if let target = InputDevice.wanted(named: deviceName), target != opened {
            return reopen("the input device is now \(InputDevice.name(of: target) ?? "unknown")")
        }
        heardLock.lock()
        let last = heard.last, patience = heard.started ? 2.0 : 4.0, zeros = heard.any && !heard.sound
        heard.any = false
        heard.sound = false
        heardLock.unlock()
        if now - last > patience { return reopen("no sound data for \(Int(patience)) s") }
        if watch.check(zeros: zeros, now: now) { reopen("only exact silence; next check after \(Int(watch.pause)) s") }
    }

    private func settingsChanged(_ id: ObjectIdentifier) {
        // Starting voice processing posts this notice as well; then the engine runs on, with the same format.
        guard !stopped, let engine, ObjectIdentifier(engine) == id,
            !engine.isRunning || engine.inputNode.outputFormat(forBus: 0) != openedFormat
        else { return }
        reopen("the audio device's settings changed")
    }

    /// Closes the engine and opens a fresh one: an engine keeps the device it was made with. A device or its new format
    /// can take a moment to settle, so failures are tried again for a minute; then the take ends with the audio so far.
    private func reopen(_ reason: String?) {
        if let reason { Self.log("\(reason); opening the microphone again") }
        if engine != nil {
            heardLock.lock()
            gapFrom = heard.last
            heardLock.unlock()
        }
        close()
        do {
            try open()
            failingSince = nil
        } catch {
            close()
            let now = Self.now
            let since = failingSince ?? now
            failingSince = since
            Self.log("could not open the microphone: \(error.localizedDescription)")
            if now - since > Self.giveUpSeconds {
                Self.log("giving up; the take ends with the audio captured so far")
                end()
            }
            nextTry = now + min(5, max(0.1, now - since))
        }
    }

    private static func silence(seconds: Double) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(max(0, min(5, seconds)) * 16_000)
        guard frames > 0, let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
            let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let samples = silence.floatChannelData?[0]
        else { return nil }
        silence.frameLength = frames
        samples.update(repeating: 0, count: Int(frames))
        return silence
    }

    /// Opens the wanted device. With voice processing, a failure tries once more without it.
    private func open() throws {
        guard let target = InputDevice.wanted(named: deviceName) else { throw RecorderError.noInput("this Mac has no input device") }
        if target != opened {
            useVoiceProcessing = wantsVoiceProcessing
            watch = DeadCaptureWatch()
        }
        do {
            try attempt(target)
        } catch where useVoiceProcessing {
            Self.log("voice processing failed (\(error.localizedDescription)); retrying without echo cancellation")
            close()
            useVoiceProcessing = false
            try attempt(target)
        }
    }

    private func attempt(_ target: AudioDeviceID) throws {
        let t0 = Date()
        func ms(_ since: Date) -> String { String(format: "%.0f ms", Date().timeIntervalSince(since) * 1000) }
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let tVP = Date()
        if useVoiceProcessing {
            try input.setVoiceProcessingEnabled(true)
            // Default ducking would quiet the playback the user is listening to.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                enableAdvancedDucking: false, duckingLevel: .min)
        }
        let vpTime = ms(tVP)
        if target != InputDevice.systemDefault() { try InputDevice.select(target, for: input, voiceProcessing: useVoiceProcessing) }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw RecorderError.noInput("the input device reports no usable audio format")
        }
        // The tap raises an Objective-C exception, which ends the process, when a device changed its rate just now.
        guard useVoiceProcessing || input.inputFormat(forBus: 0).sampleRate == format.sampleRate else {
            throw RecorderError.noInput("the input device is changing its format")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self, let copy = buffer.detachedFirstChannel() else { return }
            // The time without a microphone becomes silence, so the take's clock stays right and no two words run together.
            if let gap = noteSound(copy), let silence = Self.silence(seconds: gap) { _ = buffers.yield(silence) }
            // When full, the stream has ended with captureOverrun; the hub then ends the takes, which keep their audio so far.
            if buffers.yield(copy) == .dropped { Self.log("the capture queue is full; ending the capture") }
        }
        let tStart = Date()
        heardLock.lock()
        heard = Heard(echoCancelled: useVoiceProcessing, last: Self.now, gapFrom: gapFrom)
        heardLock.unlock()
        engine.prepare()
        try engine.start()
        opened = target
        openedFormat = format
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, id = ObjectIdentifier(engine)] _ in
            guard let self else { return }
            queue.async { [weak self] in self?.settingsChanged(id) }
        }
        let used = input.auAudioUnit.deviceID
        let name = InputDevice.name(of: target) ?? "unknown device"
        // Voice processing and AVAudioEngine may record through a private device that wraps the real one.
        let through = used == target ? "" : " (through \(InputDevice.name(of: used) ?? "device \(used)"))"
        Self.log(
            "\(name)\(through), \(Int(format.sampleRate)) Hz, \(format.channelCount) channel(s), echo cancellation "
                + "\(input.isVoiceProcessingEnabled ? "on" : "off"); setup \(ms(t0)) (voice processing \(vpTime), engine start \(ms(tStart)))")
        reports.async { [onDevice] in onDevice(name) }
    }

    /// The seconds without sound data before `buffer`, once after each reopening.
    private func noteSound(_ buffer: AVAudioPCMBuffer) -> Double? {
        var sound = false
        if let samples = buffer.floatChannelData?[0] {
            for index in 0..<Int(buffer.frameLength) where samples[index] != 0 { sound = true; break }
        }
        heardLock.lock()
        defer { heardLock.unlock() }
        heard.last = Self.now
        heard.any = true
        heard.started = true
        heard.sound = heard.sound || sound
        guard let from = heard.gapFrom else { return nil }
        heard.gapFrom = nil
        return heard.last - from - Double(buffer.frameLength) / buffer.format.sampleRate
    }
}

public enum MicrophonePermission {
    public static func require() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            // macOS ties the permission to the exact binary of an ad hoc signed program, so it asks again after an update.
            MicrophoneCapture.log("macOS asks for the microphone permission; waiting for the answer to its dialog")
            let asked = Date()
            defer { MicrophoneCapture.log(String(format: "the permission dialog took %.1f s", Date().timeIntervalSince(asked))) }
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw RecorderError.microphonePermissionDenied("the permission request was refused")
            }
        case .denied:
            throw RecorderError.microphonePermissionDenied("macOS reports access denied")
        case .restricted:
            throw RecorderError.microphonePermissionDenied("macOS reports access restricted (device policy)")
        @unknown default:
            throw RecorderError.microphonePermissionDenied("macOS reports an unknown permission state")
        }
    }
}

public enum TranscriberError: Error, LocalizedError {
    case fileMissing(String)

    public var errorDescription: String? {
        switch self {
        case .fileMissing(let path): "input file does not exist: \(path)"
        }
    }
}

public enum RecorderError: Error, LocalizedError {
    case fileMissing(String)
    case invalidAudioFile
    case microphonePermissionDenied(String)
    case captureOverrun
    case diarizationOverrun
    case noInput(String)

    public var errorDescription: String? {
        switch self {
        case .fileMissing(let path):
            "input file does not exist: \(path)"
        case .invalidAudioFile:
            "could not allocate an audio-file input buffer"
        case .microphonePermissionDenied(let state):
            "microphone access is required (\(state)). Allow wstt in System Settings > Privacy & Security > Microphone, "
                + "then run `wstt quit` and retry. If you started `wstt serve` yourself, allow the app you started it "
                + "from (e.g. the terminal) instead"
        case .captureOverrun:
            "this Mac was too busy to read the microphone in time; close competing workloads"
        case .diarizationOverrun:
            "live diarization fell about an hour behind; retry without --diarize or close competing workloads"
        case .noInput(let detail):
            "no microphone input: \(detail)"
        }
    }
}

public final class InterruptWaiter: @unchecked Sendable {
    private let events: AsyncStream<Void>
    private let source: DispatchSourceSignal

    public init() {
        signal(SIGINT, SIG_IGN)
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        events = pair.stream
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler {
            pair.continuation.yield(())
            pair.continuation.finish()
            source.cancel()
        }
        self.source = source
        source.resume()
    }

    public func wait() async {
        for await _ in events { return }
    }
}

final class AudioFileBufferReader: @unchecked Sendable {
    private static let bufferFrames: AVAudioFrameCount = 4096
    private let file: AVAudioFile
    private let speed: Double

    private init(path: String, speed: Double) throws {
        self.speed = max(speed, 0.1)
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else {
            throw RecorderError.fileMissing(path)
        }
        file = try AVAudioFile(forReading: URL(fileURLWithPath: expanded))
    }

    static func stream(path: String, speed: Double = 1) throws -> AsyncThrowingStream<AVAudioPCMBuffer, Error> {
        let reader = try AudioFileBufferReader(path: path, speed: speed)
        return AsyncThrowingStream(unfolding: { try await reader.next() })
    }

    private func next() async throws -> AVAudioPCMBuffer? {
        guard file.framePosition < file.length else { return nil }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: Self.bufferFrames
        ) else {
            throw RecorderError.invalidAudioFile
        }
        try file.read(into: buffer)
        let seconds = Double(buffer.frameLength) / file.processingFormat.sampleRate
        try await Task.sleep(for: .seconds(seconds / speed))
        return buffer.frameLength == 0 ? nil : buffer
    }
}

struct DiarizationChunker {
    private static let sampleRate = 16_000
    private static let chunkSamples = sampleRate * 10
    private var pending: [Float] = []

    mutating func append(_ samples: [Float]) -> [[Float]] {
        pending.append(contentsOf: samples)
        var chunks: [[Float]] = []
        while pending.count >= Self.chunkSamples {
            chunks.append(Array(pending.prefix(Self.chunkSamples)))
            pending.removeFirst(Self.chunkSamples)
        }
        return chunks
    }

    mutating func finish() -> [Float]? {
        guard !pending.isEmpty else { return nil }
        let tail = pending
        pending.removeAll()
        return tail
    }
}

final class IncrementalDiarizer {
    private static let sampleRate = 16_000
    private let manager: DiarizerManager
    private(set) var processedSamples = 0
    private(set) var spans: [SpeakerSpan] = []

    init(models: DiarizerModels) {
        manager = DiarizerManager()
        manager.initialize(models: models)
    }

    func process(_ samples: [Float]) throws {
        let offset = Double(processedSamples) / Double(Self.sampleRate)
        let result = try manager.performCompleteDiarization(samples, atTime: offset)
        spans.append(contentsOf: result.segments.map {
            SpeakerSpan(
                speaker: $0.speakerId,
                startSeconds: Double($0.startTimeSeconds),
                endSeconds: Double($0.endTimeSeconds),
                quality: $0.qualityScore
            )
        })
        processedSamples += samples.count
    }
}

private extension AVAudioPCMBuffer {
    /// Mono copy of channel 0 (or a plain copy when already mono).
    func detachedFirstChannel() -> AVAudioPCMBuffer? {
        guard format.channelCount > 1 else { return detachedCopy() }
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
            let copy = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: frameLength),
            let source = floatChannelData?[0], let target = copy.floatChannelData?[0]
        else { return nil }
        copy.frameLength = frameLength
        memcpy(target, source, Int(frameLength) * MemoryLayout<Float>.size)
        return copy
    }

    func detachedCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else {
            return nil
        }
        copy.frameLength = frameLength
        let source = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in 0..<min(source.count, target.count) {
            guard let sourceData = source[index].mData, let targetData = target[index].mData else {
                continue
            }
            memcpy(targetData, sourceData, Int(source[index].mDataByteSize))
            target[index].mDataByteSize = source[index].mDataByteSize
        }
        return copy
    }
}

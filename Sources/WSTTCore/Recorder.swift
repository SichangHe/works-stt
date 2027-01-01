@preconcurrency import AVFoundation
import CoreAudio
import Darwin
import FluidAudio
import Foundation

/// The running microphone. It follows the input device: a new default input, a named device that comes or goes, new
/// device settings, and a capture that delivers nothing all open a fresh engine in the same take, so its samples go on.
public final class MicrophoneCapture: @unchecked Sendable {
    /// When the default input changes while an engine is made, macOS 26 can ask for the device's format over and over for a
    /// minute (`AVAudioIOUnit::GetHWFormat`), with the engine locked. Such calls run on a thread of their own; one that is late is left behind and a fresh engine takes over.
    struct Stuck: LocalizedError {
        let step: String
        let seconds: Double
        var errorDescription: String? { "macOS did not finish \(step) within \(Int(seconds)) s" }
    }

    private final class Outcome<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Value, any Error>?
        private var leftBehind = false

        /// False when nobody waits any more.
        func deliver(_ value: Result<Value, any Error>) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            result = value
            return !leftBehind
        }

        func take() -> Result<Value, any Error>? {
            lock.lock()
            defer { lock.unlock() }
            leftBehind = result == nil
            return result
        }
    }

    /// When an input device last changed, for any take of this process.
    final class DeviceChanges: @unchecked Sendable {
        static let calmSeconds = 10.0
        private let lock = NSLock()
        private var last = -Double.infinity
        private var defaultDevice: AudioDeviceID??

        func note(now: Double) { lock.withLock { last = max(last, now) } }

        /// No change for 10 s; another default device than at the last call is a change too.
        func calm(now: Double, defaultDevice device: AudioDeviceID?) -> Bool {
            lock.withLock {
                if let known = defaultDevice, known != device { last = max(last, now) }
                defaultDevice = .some(device)
                return now - last > Self.calmSeconds
            }
        }
    }

    /// An engine being opened or used. Left behind, it may still start, but its sound is dropped.
    private final class Opening: @unchecked Sendable {
        private let lock = NSLock()
        private var dropped = false
        var engine: AVAudioEngine?
        var format: AVAudioFormat?
        var used: AudioDeviceID = 0
        var echoCancelled = false
        var name = "unknown device", usedName: String?
        var vpTime = "", startTime = ""

        var isDropped: Bool {
            get { lock.lock(); defer { lock.unlock() }; return dropped }
            set { lock.lock(); dropped = newValue; lock.unlock() }
        }
    }

    /// Runs `work` on its own thread and waits at most `seconds`. `late` runs there when `work` ends after that.
    private static func limited<Value>(
        _ step: String, seconds: Double, late: @escaping @Sendable () -> Void = {}, _ work: @escaping @Sendable () throws -> Value
    ) throws -> Value {
        let outcome = Outcome<Value>(), done = DispatchSemaphore(value: 0)
        let thread = Thread {
            let result = Result { try work() }
            if !outcome.deliver(result) { late() }
            done.signal()
        }
        thread.qualityOfService = .userInitiated
        thread.stackSize = 4 << 20
        thread.start()
        _ = done.wait(timeout: .now() + seconds)
        guard let result = outcome.take() else { throw Stuck(step: step, seconds: seconds) }
        return try result.get()
    }

    private static let bufferedFrames = 64
    private static let tick = 0.5
    private static let giveUpSeconds = 60.0
    private static let waitReportSeconds = 2.0
    private let buffers = BoundedAsyncStream<AVAudioPCMBuffer>(
        capacity: bufferedFrames,
        overflowError: RecorderError.captureOverrun
    )
    private let wantsVoiceProcessing: Bool
    private let deviceName: String?
    private let onDevice: @Sendable (String?) -> Void

    /// Fills the time without sound data, also while macOS blocks `queue`: the takes' clock, their silence rules and the
    /// reader of their lines depend on samples that go on.
    private let filling = DispatchQueue(label: "wstt.microphone.silence", qos: .userInitiated)
    private var filler: DispatchSourceTimer?

    // Everything below belongs to `queue`, except what `heardLock` guards.
    private let queue = DispatchQueue(label: "wstt.microphone", qos: .userInitiated)
    // The hub calls `stop` with its lock held and takes that lock in `onDevice`, so `onDevice` never runs on `queue`.
    private let reports = DispatchQueue(label: "wstt.microphone.reports")
    // Released when closed: macOS keeps the microphone indicator on while an engine that used the input node exists.
    private var opening: Opening?
    private var engine: AVAudioEngine? { opening?.engine }
    /// Engines closed around a device change. macOS then sends the engine's voice processing a late message, which ends the
    /// process if the engine is gone or just being freed (crash in `IOUnitPropertyListener`, macOS 26). So they are freed
    /// after the take, when no device changed for 10 s; during it only when many have piled up, which slows macOS down.
    private var retired: [AVAudioEngine] = []
    /// Shared by all takes: engines of an ended take are freed while the next take's devices may be changing.
    private static let changes = DeviceChanges()
    private var opened: AudioDeviceID?
    /// How often the present engine was started again.
    private var restarts = 0
    private var observer: NSObjectProtocol?
    private var timer: DispatchSourceTimer?
    private var stopped = false
    /// Off after voice processing failed on this device (it does not work with every Bluetooth headset).
    private var useVoiceProcessing: Bool
    private var watch = DeadCaptureWatch()
    private var failingSince: Double?
    private var nextTry = 0.0
    /// Openings with echo cancellation, one after the other, that macOS did not finish.
    private var stuckInARow = 0

    private static let stuckLock = NSLock()
    /// Questions about the devices that macOS has not answered in time. While there is one, no other is asked: each holds a thread.
    nonisolated(unsafe) private static var unanswered = 0
    nonisolated(unsafe) private static var stuckForGood = false
    nonisolated(unsafe) private static var voiceOpenings = 0
    /// macOS's echo cancellation can block itself for good during a device change (a lock inside AudioDSP, macOS 26). Then no
    /// engine with echo cancellation opens in this process any more; only a new process helps.
    static var audioIsStuck: Bool { stuckLock.withLock { stuckForGood } }

    private struct Heard { var echoCancelled = false; var last = 0.0; var sound = false; var any = false; var patience = 4.0 }
    private let heardLock = NSLock()
    private var heard = Heard()
    /// Since when sound data is missing and no silence was sent for it. Guarded by `heardLock`.
    private var gapFrom: Double?
    /// When sound data last came, whatever was opened since. Guarded by `heardLock`.
    private var lastData = MicrophoneCapture.now
    /// When `onDevice` was last told that no sound comes. Guarded by `heardLock`.
    private var lastWaitReport = 0.0

    /// `WSTT_NO_AEC=1` turns echo cancellation off even where it is asked for.
    public static var echoCancellationAllowed: Bool { ProcessInfo.processInfo.environment["WSTT_NO_AEC"] == nil }

    /// `deviceName`: record from this device while it is connected, else from the default input.
    /// `onDevice` gets the device's name at the start and after each change, and nil every 2 to 3 s while no sound comes.
    public init(echoCancellation: Bool, deviceName: String? = nil, onDevice: @escaping @Sendable (String?) -> Void = { _ in }) {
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

    /// macOS sometimes blocks these calls while devices change; the log then says which one.
    private static func timed<T>(_ step: String, _ work: () throws -> T) rethrows -> T {
        let start = now
        defer { if now - start > 1 { log(String(format: "%@ took %.1f s", step, now - start)) } }
        return try work()
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    /// With echo cancellation, the input node is Apple's voice-processing I/O, which subtracts what the Mac plays.
    /// It may deliver several channels; channel 0 is the processed microphone.
    public func start() throws -> AsyncThrowingStream<AVAudioPCMBuffer, Error> {
        try queue.sync {
            do {
                try openPatiently()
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
            let filler = DispatchSource.makeTimerSource(queue: filling)
            filler.schedule(deadline: .now() + Self.tick, repeating: Self.tick)
            filler.setEventHandler { [weak self] in self?.fillGap() }
            filler.resume()
            self.filler = filler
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
        filler?.cancel()
        filler = nil
        close()
        buffers.finish()
        if !retired.isEmpty { freeWhenCalm() }
    }

    private func freeWhenCalm() {
        queue.asyncAfter(deadline: .now() + 1) { [self] in
            guard let devices = try? askDevices() else { return freeWhenCalm() }
            if devices.wanted != opened {   // nobody else looks after the take
                opened = devices.wanted
                Self.changes.note(now: Self.now)
            }
            if Self.changes.calm(now: Self.now, defaultDevice: devices.standard) { retired = [] } else { freeWhenCalm() }
        }
    }

    /// The device to record from and the system's default one. Core Audio does not answer while macOS's sound system is
    /// blocked, so this waits at most 2 s, and that counts as a device change.
    private func askDevices() throws -> (wanted: AudioDeviceID?, wantedName: String?, standard: AudioDeviceID?) {
        let step = "asking for the input device", seconds = 2.0
        guard Self.stuckLock.withLock({ Self.unanswered == 0 }) else {
            Self.changes.note(now: Self.now)
            throw Stuck(step: step, seconds: seconds)
        }
        do {
            return try Self.limited(step, seconds: seconds, late: { Self.stuckLock.withLock { Self.unanswered -= 1 } }) { [deviceName] in
                let wanted = InputDevice.wanted(named: deviceName)
                return (wanted, wanted.flatMap { InputDevice.name(of: $0) }, InputDevice.systemDefault())
            }
        } catch {
            Self.stuckLock.withLock { Self.unanswered += 1 }   // `late` may have run already; the sum is right either way
            Self.changes.note(now: Self.now)
            Self.log(error.localizedDescription)
            throw error
        }
    }

    private func fillGap() {
        heardLock.lock()
        defer { heardLock.unlock() }
        let now = Self.now
        if gapFrom == nil, now - heard.last > heard.patience { gapFrom = heard.last }
        guard let from = gapFrom, let silence = Self.silence(seconds: now - from) else { return }
        guard buffers.yield(silence) != .terminated else { return }   // stopped, but `queue` is still blocked
        gapFrom = now
        if now - lastData > Self.waitReportSeconds, now - lastWaitReport > Self.waitReportSeconds {
            lastWaitReport = now
            reports.async { [onDevice] in onDevice(nil) }
        }
    }

    private func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        guard let opening else { return }
        self.opening = nil
        opening.isDropped = true
        let devices = try? askDevices()
        let recent = devices.map { !Self.changes.calm(now: Self.now, defaultDevice: $0.standard) } ?? true
        do {
            try Self.limited("closing the microphone", seconds: 3) { Self.shut(opening, uninitialize: recent) }
            if recent, let engine = opening.engine { retired.append(engine) }
        } catch {
            Self.log(error.localizedDescription)
            Self.changes.note(now: Self.now)
            if let engine = opening.engine { retired.append(engine) }
        }
    }

    private static func shut(_ opening: Opening, uninitialize: Bool) {
        guard let engine = opening.engine else { return }
        // The tap stays: during a device change the engine can say it is not running while macOS still delivers sound to it, and
        // sound without a tap ends the process ("required condition is false: isSink || tap != nullptr").
        engine.stop()
        if uninitialize, let unit = engine.inputNode.audioUnit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
        }
    }

    /// An engine left behind in `attempt` came back.
    private func retireLate(_ opening: Opening) {
        Self.shut(opening, uninitialize: true)
        queue.async { [self] in
            Self.log("the engine left behind came back; closed it")
            Self.changes.note(now: Self.now)
            if let engine = opening.engine { retired.append(engine) }
            if stopped { freeWhenCalm() }
        }
    }

    private func check() {
        guard !stopped else { return }
        heardLock.lock()
        let dataAge = Self.now - lastData
        heardLock.unlock()
        // Also when openings succeed, but none delivers.
        if dataAge > Self.giveUpSeconds { return giveUp() }
        // Without an answer, an engine that still delivers sound goes on.
        guard engine != nil || Self.now >= nextTry, let devices = try? askDevices() else { return }
        let now = Self.now
        // Asked at every tick: the default can change and come back, and a take with a named device does not look at it.
        let calm = Self.changes.calm(now: now, defaultDevice: devices.standard)
        if retired.count > 6, calm {
            Self.timed("freeing closed engines") { retired = [] }
        }
        guard engine != nil else { return reopen(nil) }
        if let target = devices.wanted, target != opened {
            return reopen("the input device is now \(devices.wantedName ?? "unknown")")
        }
        heardLock.lock()
        let last = heard.last, patience = heard.patience, zeros = heard.any && !heard.sound
        heard.any = false
        heard.sound = false
        heardLock.unlock()
        if now - last > patience { return reopen("no sound data for \(patience) s") }
        if watch.check(zeros: zeros, now: now) { reopen("only exact silence; next check after \(Int(watch.pause)) s") }
    }

    private func settingsChanged(_ id: ObjectIdentifier) {
        // Starting voice processing posts this notice as well; then the engine runs on, with the same format.
        guard !stopped, let opening, let engine, ObjectIdentifier(engine) == id else { return }
        Self.changes.note(now: Self.now)
        let state = try? Self.limited("asking for the audio format", seconds: 3) {
            (opening.engine?.isRunning == true, opening.engine?.inputNode.outputFormat(forBus: 0) == opening.format)
        }
        let (running, sameFormat) = state ?? (false, false)
        if running, sameFormat { return }
        // Choosing a device that is not the default one posts it too, after the start, and stops the engine. A fresh
        // engine would get the same notice again and again, so this one goes on.
        if sameFormat, restarts < 3 {
            restarts += 1
            heardLock.lock()
            if gapFrom == nil { gapFrom = heard.last }
            heard.last = Self.now
            heard.patience = 1.5   // started again, some devices deliver nothing
            heardLock.unlock()
            do {
                try Self.limited("starting the audio device again", seconds: 3) { try catchingExceptions { try opening.engine?.start() } }
                return Self.log("the audio device stopped after a change of its settings; started it again")
            } catch { Self.log("could not start the audio device again: \(error.localizedDescription)") }
        }
        reopen("the audio device's settings changed")
    }

    /// Closes the engine and opens a fresh one: an engine keeps the device it was made with. A device or its new format
    /// can take a moment to settle, so failures are tried again for a minute; then the take ends with the audio so far.
    private func reopen(_ reason: String?) {
        if let reason {
            Self.log("\(reason); opening the microphone again")
            Self.changes.note(now: Self.now)
        }
        if engine != nil {
            heardLock.lock()
            if gapFrom == nil { gapFrom = heard.last }   // else no data yet since the last opening: the gap began before it
            heardLock.unlock()
        }
        Self.timed("closing the microphone") { close() }   // at most 5 s
        do {
            try open()
            failingSince = nil
        } catch {
            close()
            let now = Self.now
            let since = failingSince ?? now
            failingSince = since
            Self.log("could not open the microphone: \(error.localizedDescription)")
            if stuckInARow >= 2 { Self.stuckLock.withLock { Self.stuckForGood = true } }
            if stuckInARow >= 2 { giveUp() }
            nextTry = now + min(5, max(0.1, now - since))
        }
    }

    private func giveUp() {
        Self.log("giving up; the take ends with the audio captured so far")
        end()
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

    /// At the start of a take there is no audio to save yet, so a device that does not settle within 3 s ends the take
    /// (longer when macOS itself is stuck).
    private func openPatiently() throws {
        let start = Self.now
        var patience = 3.0
        while true {
            do { return try open() } catch {
                if error is Stuck { patience = 15 }
                guard Self.now - start < patience else { throw error }
                Self.log("could not open the microphone: \(error.localizedDescription); trying again")
                close()
                Self.changes.note(now: Self.now)
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
    }

    /// Opens the wanted device. With voice processing, a failure tries once more without it, but a device that only changed
    /// its format just now (`noInput`) gets a second try with it first: without it the Mac's own voice would be transcribed.
    private func open() throws {
        guard let target = try askDevices().wanted else { throw RecorderError.noInput("this Mac has no input device") }
        if target != opened {
            useVoiceProcessing = wantsVoiceProcessing
            watch = DeadCaptureWatch()
        }
        do {
            do { try attempt(target) } catch RecorderError.noInput(let reason) where useVoiceProcessing {
                Self.log("could not open the microphone: \(reason); trying again with echo cancellation")
                close()
                Thread.sleep(forTimeInterval: 0.3)
                try attempt(target)
            }
        } catch where useVoiceProcessing && !(error is Stuck) {
            Self.log("voice processing failed (\(error.localizedDescription)); retrying without echo cancellation")
            close()
            useVoiceProcessing = false
            try attempt(target)
        }
    }

    private func attempt(_ target: AudioDeviceID) throws {
        let t0 = Date()
        let opening = Opening(), voiceProcessing = useVoiceProcessing
        do {
            try Self.limited(
                "opening the microphone", seconds: voiceProcessing ? 8 : 4, late: { [self] in retireLate(opening) }
            ) { [self] in try build(opening, target: target, voiceProcessing: voiceProcessing) }
            self.opening = opening
            stuckInARow = 0
        } catch {
            stuckInARow = error is Stuck && voiceProcessing ? stuckInARow + 1 : 0
            // Devices are changing: `close`, which follows, must keep this engine, as freeing it now can crash.
            Self.changes.note(now: Self.now)
            if error is Stuck { opening.isDropped = true } else { self.opening = opening }
            throw error
        }
        guard let engine = opening.engine, let format = opening.format else { throw RecorderError.noInput("the engine did not open") }
        opened = target
        restarts = 0
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, id = ObjectIdentifier(engine)] _ in
            guard let self else { return }
            queue.async { [weak self] in self?.settingsChanged(id) }
        }
        let name = opening.name
        // Voice processing and AVAudioEngine may record through a private device that wraps the real one.
        let through = opening.used == target ? "" : " (through \(opening.usedName ?? "device \(opening.used)"))"
        Self.log(
            "\(name)\(through), \(Int(format.sampleRate)) Hz, \(format.channelCount) channel(s), echo cancellation "
                + "\(opening.echoCancelled ? "on" : "off"); setup \(Self.ms(t0)) (voice processing \(opening.vpTime), engine start \(opening.startTime))")
        reports.async { [onDevice] in onDevice(name) }
    }

    private static func ms(_ since: Date) -> String { String(format: "%.0f ms", Date().timeIntervalSince(since) * 1000) }

    /// The part of `attempt` that macOS may block; runs on its own thread and touches nothing that belongs to `queue`.
    private func build(_ opening: Opening, target: AudioDeviceID, voiceProcessing: Bool) throws {
        let engine = AVAudioEngine()
        opening.engine = engine
        let input = engine.inputNode
        let tVP = Date()
        if voiceProcessing {
            // For tests: from this opening on, act as the blocked echo cancellation of `audioIsStuck`.
            if let limit = ProcessInfo.processInfo.environment["WSTT_TEST_STUCK_AFTER"].flatMap(Int.init) {
                let count = Self.stuckLock.withLock { Self.voiceOpenings += 1; return Self.voiceOpenings }
                if count > limit { Thread.sleep(forTimeInterval: 600) }
            }
            try catchingExceptions { try input.setVoiceProcessingEnabled(true) }
            // Default ducking would quiet the playback the user is listening to.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                enableAdvancedDucking: false, duckingLevel: .min)
        }
        opening.vpTime = Self.ms(tVP)
        if target != InputDevice.systemDefault() { try InputDevice.select(target, for: input, voiceProcessing: voiceProcessing) }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw RecorderError.noInput("the input device reports no usable audio format")
        }
        // The tap raises an exception when a device changed its rate just now; it may also change after this check.
        guard voiceProcessing || input.inputFormat(forBus: 0).sampleRate == format.sampleRate else {
            throw RecorderError.noInput("the input device is changing its format")
        }
        guard !opening.isDropped else { return }
        let tap: AVAudioNodeTapBlock = { [weak self, weak opening] buffer, _ in
            guard let self, opening?.isDropped == false, let copy = buffer.detachedFirstChannel() else { return }
            // The time without a microphone becomes silence, so the take's clock stays right and no two words run together.
            noteSound(copy)
            // When full, the stream has ended with captureOverrun; the hub then ends the takes, which keep their audio so far.
            if buffers.yield(copy) == .dropped { Self.log("the capture queue is full; ending the capture") }
        }
        try catchingExceptions { input.installTap(onBus: 0, bufferSize: 4096, format: format, block: tap) }
        let tStart = Date()
        heardLock.lock()
        if !opening.isDropped { heard = Heard(echoCancelled: voiceProcessing, last: Self.now) }
        heardLock.unlock()
        try catchingExceptions { engine.prepare() }
        try catchingExceptions { try engine.start() }
        opening.format = format
        opening.used = input.auAudioUnit.deviceID
        opening.name = InputDevice.name(of: target) ?? opening.name
        opening.usedName = InputDevice.name(of: opening.used)
        opening.echoCancelled = input.isVoiceProcessingEnabled
        opening.startTime = Self.ms(tStart)
    }

    /// Notes that `buffer` came and sends the silence still missing before it.
    private func noteSound(_ buffer: AVAudioPCMBuffer) {
        var sound = false
        if let samples = buffer.floatChannelData?[0] {
            for index in 0..<Int(buffer.frameLength) where samples[index] != 0 { sound = true; break }
        }
        heardLock.lock()
        defer { heardLock.unlock() }
        heard.last = Self.now
        lastData = heard.last
        heard.any = true
        heard.patience = 2
        heard.sound = heard.sound || sound
        guard let from = gapFrom else { return }
        gapFrom = nil
        if let silence = Self.silence(seconds: heard.last - from - Double(buffer.frameLength) / buffer.format.sampleRate) {
            _ = buffers.yield(silence)
        }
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

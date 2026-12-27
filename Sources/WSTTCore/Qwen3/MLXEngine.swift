import Foundation
import MLX
import MLXAudioSTT

/// Qwen3-ASR on MLX (Metal GPU), for macOS versions whose Core ML cannot run the Core ML decoder.
/// `WSTT_MLX_DEVICE=cpu` forces the CPU, only to measure what the GPU saves.
/// All MLX work runs on one dedicated thread: Metal command buffers in MLX are per thread, and evaluating from
/// the different threads a plain actor hops between aborted live dictation on macOS 15 with
/// `failed assertion _status < MTLCommandBufferStatusCommitted`.
public actor MLXEngine: Qwen3Engine {
    nonisolated public var unownedExecutor: UnownedSerialExecutor { MLXThread.shared.asUnownedSerialExecutor() }
    static let trace = ProcessInfo.processInfo.environment["WSTT_TRACE"] == "1"

    public static func load(variant: Qwen3Variant) async throws -> MLXEngine {
        let root = try await Qwen3Assets.ensure(variant)
        if ProcessInfo.processInfo.environment["WSTT_MLX_DEVICE"] == "cpu" {
            Device.setDefault(device: Device(.cpu))
        }
        let engine = MLXEngine()
        try await engine.loadModel(root: root)
        return engine
    }

    private(set) var loaded: Qwen3ASRModel?
    var model: Qwen3ASRModel { loaded! }

    private func loadModel(root: URL) async throws {
        loaded = try await Qwen3ASRModel.fromModelDirectory(root)
        FileHandle.standardError.write(Data("mlx device: \(Device.defaultDevice())\n".utf8))
    }

    public func unload() {
        loaded = nil
        Memory.clearCache()
    }

    public func transcribe(_ samples: [Float], language: String?, unlessStaleAt deadline: Date?) throws -> String? {
        if let deadline, Date() > deadline { return nil }
        return try transcribe(samples, language: language)
    }

    /// Transcribes 16 kHz mono audio of up to about 30 seconds. Expensive: it holds the GPU and the only MLX thread until it returns,
    /// so other calls wait. On an M1, whole short jobs took 0.5 s for one word, 1.5 s for 5 s and 2.4 s for 10 s of audio (1.7B).
    public func transcribe(_ samples: [Float], language: String?) throws -> String {
        guard samples.count >= 3_200, loaded != nil else { return "" }
        let started = Date()
        let audio = MLXArray(samples)
        let text = SpeechCheck.transcribe(samples: samples.count, language: language, hint: SpeechCheck.hint(samples: samples.count)) { hint, language in
            DecoderLoop.strip(
                model.generate(
                    audio: audio, maxTokens: SpeechCheck.tokenLimit(samples: samples.count), context: hint, language: language
                ).text
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if Self.trace {
            FileHandle.standardError.write(
                Data(
                    String(
                        format: "trace: mlx %@ audio %.1fs took %.0f ms, peak memory %d MB\n",
                        "\(Device.defaultDevice())", Double(samples.count) / 16_000,
                        Date().timeIntervalSince(started) * 1000, Memory.peakMemory / 1_000_000
                    ).utf8))
        }
        return text
    }
}

/// A serial executor that runs every job on the same thread.
final class MLXThread: Thread, SerialExecutor, @unchecked Sendable {
    static let shared: MLXThread = {
        let thread = MLXThread()
        thread.name = "wstt.mlx"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 16 << 20
        thread.start()
        return thread
    }()

    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        condition.lock()
        jobs.append(unowned)
        condition.signal()
        condition.unlock()
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor { UnownedSerialExecutor(ordinary: self) }

    override func main() {
        while true {
            condition.lock()
            while jobs.isEmpty { condition.wait() }
            let job = jobs.removeFirst()
            condition.unlock()
            job.runSynchronously(on: asUnownedSerialExecutor())
        }
    }
}

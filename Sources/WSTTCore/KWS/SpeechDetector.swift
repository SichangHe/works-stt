import CryptoKit
import CSherpaOnnx
import Foundation

/// Tells speech from other sound with Silero VAD v6 (MIT, 2.3 MB), run by sherpa-onnx on the CPU: about 1% of a core.
/// Measured on 2,000 five-second noises (ESC-50) it starts on 11%, never on keys, clicks or knocks, where loudness starts on 97%;
/// it hears at least 98% of 0.4 s bits of speech down to 0.003 RMS. One thread calls `feed`.
public final class SpeechDetector: @unchecked Sendable {
    private let handle: OpaquePointer
    private(set) var speaking = false

    /// Lower values miss less speech and start on more noise. 0.3 and 0.05 s: on 33% of the noises above, and on all of 2,400
    /// five-second sentences mixed with noise up to as loud as they are.
    init(modelPath: String, threshold: Float = 0.5, shortest: Float = 0.1) throws {
        let model = strdup(modelPath)!
        let provider = strdup("cpu")!
        defer { free(model); free(provider) }
        var config = SherpaOnnxVadModelConfig()
        config.silero_vad.model = UnsafePointer(model)
        config.silero_vad.threshold = threshold
        config.silero_vad.min_speech_duration = shortest
        config.silero_vad.min_silence_duration = 0.5
        config.silero_vad.window_size = 512
        config.silero_vad.max_speech_duration = 20
        config.sample_rate = 16_000
        config.num_threads = 1
        config.provider = UnsafePointer(provider)
        guard let handle = SherpaOnnxCreateVoiceActivityDetector(&config, 30) else { throw SpeechDetectorError.create }
        self.handle = handle
    }

    deinit { SherpaOnnxDestroyVoiceActivityDetector(handle) }

    /// True where speech starts, false where it ends (after 0.5 s without it), else nil.
    @discardableResult
    func feed(_ samples: [Float]) -> Bool? {
        guard !samples.isEmpty else { return nil }
        samples.withUnsafeBufferPointer { SherpaOnnxVoiceActivityDetectorAcceptWaveform(handle, $0.baseAddress, Int32($0.count)) }
        // It also collects the audio of each stretch, which nobody needs here.
        while SherpaOnnxVoiceActivityDetectorEmpty(handle) == 0 { SherpaOnnxVoiceActivityDetectorPop(handle) }
        let now = SherpaOnnxVoiceActivityDetectorDetected(handle) == 1
        defer { speaking = now }
        return now == speaking ? nil : now
    }
}

enum SpeechDetectorError: Error, LocalizedError {
    case create

    var errorDescription: String? { "sherpa-onnx could not create the speech detector (bad model file)" }
}

/// The speech detector's model file, beside the keyword model in the cache.
public enum SpeechAssets {
    static let sha256 = "597d30b3ec076608d059477bb14cfeffdf951bf5cae370d38f65d33bbfe82004"
    static let url = URL(string: "https://raw.githubusercontent.com/snakers4/silero-vad/v6.0/src/silero_vad/data/silero_vad.onnx")!

    static var file: URL {
        KeywordAssets.directory.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("vad/silero_vad-v6.0.onnx")
    }

    public static var isInstalled: Bool { FileManager.default.fileExists(atPath: file.path) }

    /// The file's path if it is already cached; never downloads.
    static func cached() -> String? { isInstalled ? file.path : nil }

    /// The cached file's path, downloaded and verified first when it is missing.
    @discardableResult
    public static func ensure() async throws -> String {
        if let path = cached() { return path }
        var attempt = 1
        while true {   // GitHub's raw files answer 503 now and then
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw KeywordAssetError.download(http.statusCode) }
                guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256 else { throw KeywordAssetError.checksum }
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                return file.path
            } catch where attempt < 4 {
                try await Task.sleep(for: .seconds(2 * attempt))
                attempt += 1
            }
        }
    }
}

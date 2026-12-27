import Foundation

/// Transcribes 16 kHz mono audio with Qwen3-ASR.
public protocol Qwen3Engine: Sendable {
    func transcribe(_ samples: [Float], language: String?) async throws -> String
    /// Like `transcribe`, but returns nil without decoding when the engine reaches this job after `deadline`:
    /// the check runs on the engine's own queue, so work that waited too long behind other jobs is dropped.
    func transcribe(_ samples: [Float], language: String?, unlessStaleAt deadline: Date?) async throws -> String?
    /// Work nobody waits for, up to about 30 s of audio: other jobs go first at every step. Nil when `wanted` turned
    /// false, or when this engine cannot take turns (Core ML).
    func transcribeInTurns(_ samples: [Float], language: String?, wanted: @Sendable () -> Bool) async throws -> String?
    /// Gives the model's memory back. Later calls return no text.
    func unload() async
}

extension Qwen3Engine {
    public func unload() async {}

    public func transcribeInTurns(_ samples: [Float], language: String?, wanted: @Sendable () -> Bool) async throws -> String? { nil }

    public func transcribe(_ samples: [Float]) async throws -> String {
        try await transcribe(samples, language: nil)
    }
}

/// Which runtime executes the model.
/// Core ML has the best measured speed, but its int8 stateful decoder compiled for 7+ minutes without finishing
/// on a hosted macOS 15.8 runner, and needs macOS 15 at all. MLX runs on macOS 14 and 15 and uses the GPU.
public enum Qwen3Backend: String, Sendable {
    case coreml
    case mlx

    public static var current: Qwen3Backend {
        choose(
            override: ProcessInfo.processInfo.environment["WSTT_BACKEND"],
            macOS: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
    }

    /// `WSTT_BACKEND=coreml|mlx` overrides; otherwise Core ML on macOS 26 or newer, MLX before. Core ML cannot run
    /// before macOS 15, so there the override is ignored: the model files must match the engine that loads them.
    static func choose(override: String?, macOS: Int) -> Qwen3Backend {
        guard macOS >= 15 else { return .mlx }
        return override.flatMap(Qwen3Backend.init(rawValue:)) ?? (macOS >= 26 ? .coreml : .mlx)
    }
}

import Foundation
import MLX
import MLXAudioSTT

private struct StepClock {
    private var mark = Date()
    private(set) var longest = 0.0
    private(set) var steps = 0

    mutating func end() {
        longest = max(longest, Date().timeIntervalSince(mark))
        steps += 1
    }
    mutating func begin() { mark = Date() }
}

extension MLXEngine {
    /// Mel frames the audio encoder attends over at once (8 s). No attention crosses these windows, so encoding them
    /// one by one gives what encoding them together gives.
    private static let windowFrames = 800
    /// Prompt tokens read in one step.
    private static let promptStep = 64

    /// Ends a step: jobs that wait for this engine run now. False when the result is no longer wanted.
    private func makeWay(_ clock: inout StepClock, _ wanted: @Sendable () -> Bool) async -> Bool {
        clock.end()
        await Task.yield()
        clock.begin()
        return wanted()
    }

    /// The library's decode loop (`generateSingleChunk` at temperature 0) in small steps. After each, work that waits
    /// for this engine runs first, so a long decode here holds up other audio by one step instead of seconds.
    public func transcribeInTurns(_ samples: [Float], language: String?, wanted: @Sendable () -> Bool) async throws -> String? {
        guard samples.count >= 3_200 else { return "" }
        let started = Date()
        var clock = StepClock()
        guard await makeWay(&clock, wanted), loaded != nil, let tokenizer = model.tokenizer else { return nil }

        let (mel, _, audioTokens) = model.preprocessAudio(MLXArray(samples))
        let hint = SpeechCheck.hint(samples: samples.count)
        let prompt = model.buildPrompt(numAudioTokens: audioTokens, context: hint, language: language)
        let ids = prompt.reshaped(-1).asArray(Int32.self)
        let pad = Int32(model.config.audioTokenId)
        guard let audioStart = ids.firstIndex(of: pad) else { return nil }
        eval(mel)
        guard await makeWay(&clock, wanted) else { return nil }

        var encoded: [MLXArray] = []
        let frames = mel.dim(2)
        for start in stride(from: 0, to: frames, by: Self.windowFrames) {
            let part = mel[0..., 0..., start..<min(frames, start + Self.windowFrames)]
            let features = model.getAudioFeatures(part, featureAttentionMask: MLXArray.ones([1, part.dim(2)]).asType(.int32))
            eval(features)
            encoded.append(features)
            guard await makeWay(&clock, wanted) else { return nil }
        }
        let audio = MLX.concatenated(encoded, axis: 0)
        let audioEnd = audioStart + audioTokens
        guard audio.dim(0) == audioTokens, audioEnd < ids.count else { return nil }

        let cache = model.makeCache()
        var logits: MLXArray?
        var position = 0
        while position < ids.count {
            // A step holds only text or only audio: text is embedded by the model, audio is given as it was encoded.
            let isAudio = position >= audioStart && position < audioEnd
            let limit = position < audioStart ? audioStart : isAudio ? audioEnd : ids.count
            let end = min(limit, position + Self.promptStep)
            let part = MLXArray(Array(ids[position..<end])).expandedDimensions(axis: 0)
            var embeddings: MLXArray?
            if isAudio, let type = logits?.dtype {
                embeddings = audio[(position - audioStart)..<(end - audioStart)].asType(type).expandedDimensions(axis: 0)
            }
            let next = model(inputIds: part, inputEmbeddings: embeddings, cache: cache)
            eval(next)
            logits = next
            position = end
            guard await makeWay(&clock, wanted) else { return nil }
        }

        var tokens: [Int] = []
        while let current = logits, tokens.count < SpeechCheck.tokenLimit(samples: samples.count) {
            let token = current[0..., -1, 0...].argMax(axis: -1).item(Int.self)
            if token == 151_645 || token == 151_643 { break }   // the model's two end tokens
            tokens.append(token)
            if tokens.count >= 24, Set(tokens.suffix(24)).count <= 3 { break }   // a loop, as in the library
            let next = model(inputIds: MLXArray([Int32(token)]).expandedDimensions(axis: 0), cache: cache)
            eval(next)
            logits = next
            guard await makeWay(&clock, wanted) else { return nil }
        }
        Memory.clearCache()
        var text = tokenizer.decode(tokens: tokens)
        if let marker = text.range(of: "<asr_text>") { text = String(text[marker.upperBound...]) }
        text = DecoderLoop.strip(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if Self.trace {
            FileHandle.standardError.write(
                Data(
                    String(
                        format: "trace: in turns %.1f s audio, %d steps, longest %.0f ms, all %.0f ms\n",
                        Double(samples.count) / 16_000, clock.steps, clock.longest * 1000, Date().timeIntervalSince(started) * 1000
                    ).utf8))
        }
        // Not speech, or the hint repeated: no text is better here than a second long decode.
        return SpeechCheck.isFiller(text) || Vocabulary.echoes(hint, in: text) ? "" : text
    }
}

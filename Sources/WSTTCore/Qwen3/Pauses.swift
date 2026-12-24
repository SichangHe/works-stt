import Foundation

/// The model ends a sentence at a long silence, also where the speaker only stopped to think ("I think. The worker
/// should. Take it."), so long silences are shortened before decoding.
enum Pauses {
    private static let rate = 16_000
    private static let frame = rate / 50
    /// Only a silence longer than this is shortened, to `kept`.
    static let longest = rate / 2
    static let kept = rate * 3 / 10

    /// `samples` with every long quiet stretch cut to `kept`, half of it from each end, so no word loses its edge.
    /// Quiet is relative to the clip: under 3 times its quietest tenth, and under a tenth of its loudest speech.
    static func shorten(_ samples: [Float]) -> [Float] {
        let count = samples.count / frame
        guard count >= 25 else { return samples }
        let levels = (0..<count).map { index -> Float in
            var sum: Float = 0
            for value in samples[(index * frame)..<((index + 1) * frame)] { sum += value * value }
            return (sum / Float(frame)).squareRoot()
        }
        let sorted = levels.sorted()
        let quiet = min(max(0.002, sorted[count / 10] * 3), sorted[count * 95 / 100] * 0.1)
        var result: [Float] = []
        var copied = 0
        var index = 0
        while index < count {
            guard levels[index] < quiet else { index += 1; continue }
            var end = index
            while end < count, levels[end] < quiet { end += 1 }
            if (end - index) * frame > longest {
                result += samples[copied..<(index * frame + kept / 2)]
                copied = end * frame - kept / 2
            }
            index = end
        }
        return copied == 0 ? samples : result + samples[copied...]
    }
}

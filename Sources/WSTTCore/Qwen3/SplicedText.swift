/// Two texts of overlapping audio as one: `before` ends with the shared part and `after` begins with it.
/// `shared` is that part as it was heard alone; only its number of words counts.
/// The texts meet at up to three words that both have, as near the middle of the shared part as possible, because the
/// model errs most where a recording begins or ends. Nil when no such words are found.
func splicedText(_ before: String, _ after: String, shared: String) -> String? {
    let old = before.split(whereSeparator: \.isWhitespace)
    let new = after.split(whereSeparator: \.isWhitespace)
    let count = shared.split(whereSeparator: \.isWhitespace).count
    let run = min(3, count)
    guard run >= 2, old.count >= run, new.count >= run else { return nil }
    func bare(_ words: [Substring]) -> [String] { words.map { $0.lowercased().filter { $0.isLetter || $0.isNumber } } }
    let (oldBare, newBare) = (bare(old), bare(new))
    /// How far the two hearings may differ in the number of words before the meeting point; more is another place with the same words.
    let slack = 1 + count / 8
    let sharedStart = old.count - count
    var best: (old: Int, new: Int, cost: Int)?
    for start in 0...(new.count - run) where start + run <= count + slack {
        for place in max(0, sharedStart + start - slack)...max(0, sharedStart + start + slack) where place + run <= old.count {
            guard oldBare[place..<(place + run)] == newBare[start..<(start + run)] else { continue }
            let cost = abs(2 * start + run - count) + 2 * abs(place - sharedStart - start)
            if best == nil || cost < best!.cost { best = (place, start, cost) }
        }
    }
    guard let best else { return nil }
    let half = run / 2
    return (old[..<(best.old + half)] + new[(best.new + half)...]).joined(separator: " ")
}

/// A text cut into words, each Chinese or Japanese character being one, to compare two hearings of the same speech.
struct HeardWords {
    let text: String
    /// Where each word starts in `text`.
    private(set) var starts: [String.Index] = []
    /// The words without punctuation and capitals.
    private(set) var bare: [String] = []

    init(_ text: String) {
        self.text = text
        var inWord = false
        for index in text.indices {
            let character = text[index]
            if character.isWhitespace {
                inWord = false
            } else if character.isLetter || character.isNumber {
                let alone = character.unicodeScalars.first.map { $0.properties.isIdeographic || (0x3040...0x30FF).contains($0.value) } ?? false
                if inWord, !alone {
                    bare[bare.count - 1] += character.lowercased()
                } else {
                    starts.append(index)
                    bare.append(character.lowercased())
                }
                inWord = !alone
            }
        }
    }
}

/// `before`, whose end was heard again as the beginning of `after`, and the rest of `after`. `shared` is the number of words in
/// the part they share. The shared parts are aligned as a whole, because a repeated phrase fits in several places, and the
/// texts meet near its middle, because the model errs most where a recording begins or ends. Nil when they do not fit.
func splicedText(_ before: String, _ after: String, shared: Int) -> String? {
    let old = HeardWords(before), new = HeardWords(after)
    // The shared part can have a few words more or fewer in each hearing.
    let from = max(0, old.bare.count - shared - shared / 4 - 3)
    let rows = old.bare.count - from, columns = min(new.bare.count, shared + shared / 4 + 3)
    guard rows > 0, columns > 0 else { return nil }
    // Best alignment of an end of `before` with a beginning of `after`: a match counts 2, any difference -1. What `before`
    // says ahead of the shared part and `after` says behind it is free.
    var score = [[Int]](repeating: [Int](repeating: 0, count: columns + 1), count: rows + 1)
    for column in 1...columns { score[0][column] = -column }
    for row in 1...rows {
        for column in 1...columns {
            let same = old.bare[from + row - 1] == new.bare[column - 1]
            score[row][column] = max(score[row - 1][column - 1] + (same ? 2 : -1), score[row - 1][column] - 1, score[row][column - 1] - 1)
        }
    }
    var row = rows
    var column = score[rows].indices.max { score[rows][$0] < score[rows][$1] }!
    let end = column
    var met: [(old: Int, new: Int)] = []
    while column > 0, row > 0 {
        let same = old.bare[from + row - 1] == new.bare[column - 1]
        if score[row][column] == score[row - 1][column - 1] + (same ? 2 : -1) {
            (row, column) = (row - 1, column - 1)
            if same { met.append((from + row, column)) }
        } else if score[row][column] == score[row - 1][column] - 1 {
            row -= 1
        } else {
            column -= 1
        }
    }
    guard met.count >= 2, met.count * 4 >= max(rows - row, end) * 3 else { return nil }
    let meeting = met.min { abs(2 * $0.new - end) < abs(2 * $1.new - end) }!
    return String(old.text[..<old.starts[meeting.old]] + new.text[new.starts[meeting.new]...])
}

/// Whether two hearings of the same speech agree in three quarters of the words of the longer one, and in their number
/// but for a filler or two: a hearing that skipped a phrase must not replace one that has it.
func hearingsAgree(_ one: String, _ other: String) -> Bool {
    let a = HeardWords(one).bare, b = HeardWords(other).bare
    let longer = max(a.count, b.count)
    guard abs(a.count - b.count) <= max(2, longer / 10) else { return false }
    var line = [Int](repeating: 0, count: b.count + 1)
    for word in a {
        var corner = 0
        for (column, candidate) in b.enumerated() {
            let above = line[column + 1]
            line[column + 1] = word == candidate ? corner + 1 : max(above, line[column])
            corner = above
        }
    }
    return line[b.count] * 4 >= longer * 3
}

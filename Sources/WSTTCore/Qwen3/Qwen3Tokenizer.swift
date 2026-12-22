import Foundation

/// Byte-level BPE tokenizer. The model's fixed prompt tokens come from speakey.json.
struct Qwen3Tokenizer: Sendable {
    private let pieces: [Int: [UInt8]]
    private let ids: [[UInt8]: Int]
    private let longest: Int
    static let firstSpecialToken = 151_643
    /// `<|im_end|>`
    static let messageEnd = 151_645

    init(vocabURL: URL) throws {
        let table = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: vocabURL))
        let reverse = Self.unicodeToByte()
        var pieces: [Int: [UInt8]] = [:]
        pieces.reserveCapacity(table.count)
        for (token, id) in table {
            pieces[id] = token.unicodeScalars.compactMap { reverse[$0] }
        }
        self.init(pieces: pieces)
    }

    init(pieces: [Int: [UInt8]]) {
        self.pieces = pieces
        var ids: [[UInt8]: Int] = [:]
        ids.reserveCapacity(pieces.count)
        for (id, bytes) in pieces where id < Self.firstSpecialToken && !bytes.isEmpty { ids[bytes] = id }
        self.ids = ids
        longest = min(32, ids.keys.map(\.count).max() ?? 0)
    }

    /// Takes the longest known piece at each position. The merge table is not in the assets, so a rare word may be
    /// split differently than in training; the text it spells is the same.
    func encode(_ text: String) -> [Int] {
        let bytes = Array(text.utf8)
        var result: [Int] = []
        var start = 0
        while start < bytes.count {
            var length = min(longest, bytes.count - start)
            while length > 0 {
                if let id = ids[Array(bytes[start..<(start + length)])] {
                    result.append(id)
                    break
                }
                length -= 1
            }
            start += max(1, length)
        }
        return result
    }

    func decode(_ ids: [Int]) -> String {
        var bytes: [UInt8] = []
        for id in ids where id < Self.firstSpecialToken {
            bytes.append(contentsOf: pieces[id] ?? [])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func unicodeToByte() -> [Unicode.Scalar: UInt8] {
        var printable = Array(33...126) + Array(161...172) + Array(174...255)
        var mapping: [Unicode.Scalar: UInt8] = [:]
        for byte in printable { mapping[Unicode.Scalar(UInt32(byte))!] = UInt8(byte) }
        var extra: UInt32 = 0
        for byte in 0..<256 where !printable.contains(byte) {
            mapping[Unicode.Scalar(256 + extra)!] = UInt8(byte)
            extra += 1
        }
        printable.removeAll()
        return mapping
    }
}

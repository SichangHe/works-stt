import Foundation

/// `transcribe` and `record` run inside `serve`, so every wstt command shares one copy of the models.
/// Protocol on the control socket: the client sends `JOB {request json}\n`; the server answers with lines
/// `P {"text":…}` (live partial), `T {"text":…}` (unfinished segment), `L [lines]` (finished segments labeled so far),
/// `K {"word":…,"seconds":…}` (keyword heard), `S {"index":…,"start":…,"text":…}` (segment committed),
/// `J {"first":…,"last":…,"text":…}` (segments heard again as one recording), all for `record`,
/// `M {"event":…,"seconds":…}` (`mode: live`, `mode: standby`, `speech: start`, `speech: end`, `done:`, `lost: FROM`, only with `standby`; `mic: NAME`, `mic-wait:`, only with `device`),
/// then one `D {result json}` or `E {"text":…}`. For `record`, the client sends an empty line (or closes) to stop, and
/// with `standby` the lines `live` and `standby SECONDS`.
public struct JobRequest: Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case transcribe, record }
    public var kind: Kind
    public var paths: [String] = []
    public var input: String?
    public var speed: Double = 1
    public var diarize = false
    public var language: String?
    public var variant: String
    public var compute: String
    /// `record`: keyword spotting on the microphone; `nil` is off (also what a client from before keyword spotting sends).
    public var keywords: KeywordSettings?
    /// `record`: send `J` messages; `nil` is off (also what an older client sends).
    public var join: Bool?
    /// `record`: the spotted words that wake the model; it rests until then. `nil`: no standby (also what an older client sends).
    public var standby: [String]?
    /// `record`: the microphone's name, "" for the default input; then `M` messages `mic: NAME` tell the device in use.
    /// `nil`: the default input, no such messages (also what an older client sends).
    public var device: String?
    /// `record`: never use or load the large model. `nil`: off. An older server ignores it; the empty `standby` sent with it keeps the model at rest there.
    public var noModel: Bool?
    /// `record`: a named pipe that gets the sound as 16 kHz mono s16le; `nil`: none.
    public var audioTo: String?
    /// `transcribe`: let every other job go first; `nil` is off.
    public var background: Bool?

    public init(kind: Kind, model: ModelOptions, keywords: KeywordSettings? = nil) {
        self.keywords = keywords
        self.kind = kind
        diarize = model.diarize
        language = model.language
        variant = model.variant.rawValue
        compute = model.compute.rawValue
    }
}

public struct JobFile: Codable, Sendable {
    public let path: String
    public let rendered: String
    public let seconds: Double
}

public struct JobResult: Codable, Sendable {
    public var files: [JobFile] = []
    public var rendered = ""
    /// `record`: final labeled pieces, one per segment or speaker turn.
    public var pieces: [TranscriptLine] = []
    public var speechSeconds = 0.0
    public var finalizeSeconds = 0.0
}

struct JobText: Codable { let text: String }

/// A committed segment of a `record` take: it can no longer change (`S` messages).
struct SegmentEvent: Codable {
    let index: Int
    let start: Double
    let text: String
}

struct ModeEvent: Codable {
    let event: String
    let seconds: Double
}

struct JoinedEvent: Codable {
    let first: Int
    let last: Int
    let text: String
}

/// Serializes writes to one client connection.
final class JobConnection: @unchecked Sendable {
    let fd: Int32
    private let lock = NSLock()
    private var answered = false
    init(fd: Int32) { self.fd = fd }

    /// False once the client is gone.
    var isOpen: Bool {
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return count > 0 || (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
    }

    func send(_ tag: String, _ value: some Encodable) {
        guard let json = try? JSONEncoder().encode(value) else { return }
        let bytes = Array((tag + " ").utf8) + Array(json) + [10]
        lock.lock()
        defer { lock.unlock() }
        // After the answer the descriptor is closed, and its number may belong to another client.
        guard !answered else { return }
        answered = tag == "D" || tag == "E"
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written <= 0 { return }
            offset += written
        }
    }
}

public enum JobClient {
    /// Runs the request in `serve`, starting it with the request's model if it is not running.
    /// `stop` is awaited for `record`; when it returns, the server is told to finish the take.
    public static func run(
        _ request: JobRequest, stop: (@Sendable () async -> Void)? = nil,
        onPartial: @escaping @Sendable (String) -> Void,
        onTail: (@Sendable (String) -> Void)? = nil,
        onPieces: (@Sendable ([TranscriptLine]) -> Void)? = nil,
        onKeyword: (@Sendable (KeywordHit) -> Void)? = nil,
        onSegment: (@Sendable (Int, Double, String) -> Void)? = nil,
        onJoined: (@Sendable (Int, Int, String) -> Void)? = nil,
        onMode: (@Sendable (String, Double) -> Void)? = nil,
        commands: AsyncStream<String>? = nil
    ) async throws -> JobResult {
        var fd = ControlSocket.connectClient()
        if fd == nil {
            fd = try await ControlClient.launchAndConnect(
                arguments: ["--model", request.variant, "--compute", request.compute] + (request.noModel == true ? ["--no-model"] : []))
        }
        guard let fd else { throw ControlError.notReachable }
        defer { close(fd) }
        let line = Array("JOB ".utf8) + Array(try JSONEncoder().encode(request)) + [10]
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let stopper = stop.map { stop in
            Task {
                await stop()
                var byte: UInt8 = 10
                _ = write(fd, &byte, 1)
            }
        }
        defer { stopper?.cancel() }
        let sender = commands.map { commands in
            Task {
                for await command in commands where StandbyCommand(command) != nil {
                    let bytes = Array((command + "\n").utf8)
                    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                }
            }
        }
        defer { sender?.cancel() }
        var pending: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { throw ControlError.serverFailed("wstt serve closed the connection; see \(ControlSocket.logPath)") }
            pending.append(contentsOf: buffer[0..<count])
            while let newline = pending.firstIndex(of: 10) {
                let message = Array(pending[..<newline])
                pending.removeSubrange(...newline)
                guard message.count >= 2 else { continue }
                let body = Data(message.dropFirst(2))
                switch message[0] {
                case UInt8(ascii: "P"): onPartial((try? JSONDecoder().decode(JobText.self, from: body))?.text ?? "")
                case UInt8(ascii: "K"):
                    if let hit = try? JSONDecoder().decode(KeywordHit.self, from: body) { onKeyword?(hit) }
                case UInt8(ascii: "S"):
                    if let segment = try? JSONDecoder().decode(SegmentEvent.self, from: body) { onSegment?(segment.index, segment.start, segment.text) }
                case UInt8(ascii: "J"):
                    if let joined = try? JSONDecoder().decode(JoinedEvent.self, from: body) { onJoined?(joined.first, joined.last, joined.text) }
                case UInt8(ascii: "M"):
                    if let mode = try? JSONDecoder().decode(ModeEvent.self, from: body) { onMode?(mode.event, mode.seconds) }
                case UInt8(ascii: "T"): onTail?((try? JSONDecoder().decode(JobText.self, from: body))?.text ?? "")
                case UInt8(ascii: "L"):
                    if let pieces = try? JSONDecoder().decode([TranscriptLine].self, from: body) { onPieces?(pieces) }
                case UInt8(ascii: "D"): return try JSONDecoder().decode(JobResult.self, from: body)
                case UInt8(ascii: "E"):
                    throw ControlError.serverFailed((try? JSONDecoder().decode(JobText.self, from: body))?.text ?? "failed")
                default: continue
                }
            }
        }
    }
}

/// What a client of a `record` job with standby may ask for, one line each.
enum StandbyCommand: Equatable {
    case live
    case standby(seconds: Double)

    init?(_ line: String) {
        let parts = line.split(separator: " ")
        if parts == ["live"] {
            self = .live
        } else if parts.count == 2, parts[0] == "standby", let seconds = Double(parts[1]), seconds >= 0, seconds < 1e9 {
            self = .standby(seconds: seconds)
        } else {
            return nil
        }
    }
}

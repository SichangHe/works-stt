import Darwin
import Foundation

/// Hands a take's sound (16 kHz mono, 16-bit little endian) to whoever reads a named pipe. It never blocks the take and
/// never ends it: without a reader the sound is dropped, and a new reader starts with the newest sound. A reader that falls
/// more than 10 s behind gets silence of the same length for what it missed, so its clock stays right.
public final class AudioPipe: @unchecked Sendable {
    private static let maxBacklog = 10 * 32_000
    private let path: String
    private let queue = DispatchQueue(label: "wstt.audio-pipe")
    private var fd: Int32 = -1
    private var backlog = Data()
    private var missedBytes = 0
    private var nextOpen = Date.distantPast
    private var lastProblem = ""

    init(path: String) { self.path = path }

    deinit { if fd >= 0 { Darwin.close(fd) } }

    func send(_ samples: [Float]) {
        queue.async { [self] in
            guard connect() else { return }
            var bytes = Data(capacity: samples.count * 2)
            for sample in samples {
                let value = UInt16(bitPattern: Int16(max(-1, min(1, sample)) * 32_767))
                bytes.append(UInt8(value & 0xFF))
                bytes.append(UInt8(value >> 8))
            }
            backlog.append(bytes)
            flush()
            if backlog.count > Self.maxBacklog {
                missedBytes += backlog.count
                backlog.removeAll()
            }
        }
    }

    /// Writes what the pipe still takes, then closes it.
    func finish() {
        queue.sync {
            if fd >= 0 { flush() }
            disconnect()
        }
    }

    private func connect() -> Bool {
        if fd >= 0 { return true }
        guard Date() >= nextOpen else { return false }
        nextOpen = Date().addingTimeInterval(0.25)
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else {
            problem("\(path) is not a named pipe; make it with mkfifo")
            return false
        }
        fd = Darwin.open(path, O_WRONLY | O_NONBLOCK)
        if fd < 0 {
            if errno != ENXIO { problem("cannot open \(path): \(String(cString: strerror(errno)))") }   // ENXIO: no reader yet
            return false
        }
        problem("a reader opened \(path)")
        return true
    }

    private func disconnect() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
        backlog.removeAll()
        missedBytes = 0
    }

    private func flush() {
        while missedBytes > 0 {
            let count = write(Data(count: min(missedBytes, 32_000)))
            if count <= 0 { return }
            missedBytes -= count
        }
        while !backlog.isEmpty {
            let count = write(backlog)
            if count <= 0 { return }
            backlog = Data(backlog.dropFirst(count))
        }
    }

    /// The bytes the pipe took; 0 when it is full or the reader has gone.
    private func write(_ data: Data) -> Int {
        let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if count < 0, errno != EAGAIN, errno != EINTR {
            problem("the reader of \(path) has gone")
            disconnect()
        }
        return max(0, count)
    }

    private func problem(_ message: String) {
        guard message != lastProblem else { return }
        lastProblem = message
        MicrophoneCapture.log("audio pipe: \(message)")
    }
}

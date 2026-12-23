import Darwin
import Foundation

public enum ServerLogSanitizer {
    private static let tokenFragmentRegex = try! NSRegularExpression(
        pattern: #"#token=[^\s"'&]+"#,
        options: []
    )
    private static let bearerRegex = try! NSRegularExpression(
        pattern: #"Bearer\s+[A-Za-z0-9._~+/=-]+"#,
        options: [.caseInsensitive]
    )

    public static func sanitize(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let step1 = tokenFragmentRegex.stringByReplacingMatches(
            in: text,
            options: [],
            range: NSRange(text.startIndex..., in: text),
            withTemplate: "#token=[REDACTED]"
        )
        return bearerRegex.stringByReplacingMatches(
            in: step1,
            options: [],
            range: NSRange(step1.startIndex..., in: step1),
            withTemplate: "Bearer [REDACTED]"
        )
    }
}

/// Accumulates arbitrary pipe chunks into bounded complete lines so redaction regexes
/// and multi-byte UTF-8 sequences are never split across chunk boundaries.
public struct LineBufferedLogAccumulator: Sendable {
    public static let defaultMaxLineBytes = 8_192

    public let maxLineBytes: Int
    private var buffer = Data()

    public init(maxLineBytes: Int = LineBufferedLogAccumulator.defaultMaxLineBytes) {
        self.maxLineBytes = max(128, maxLineBytes)
    }

    public mutating func append(_ chunk: Data) -> [String] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var lines: [String] = []

        while let newlineIndex = buffer.firstIndex(of: 0x0a) {
            let lineEnd = buffer.index(after: newlineIndex)
            let slice = buffer.subdata(in: buffer.startIndex..<lineEnd)
            buffer.removeSubrange(buffer.startIndex..<lineEnd)
            lines.append(String(decoding: slice, as: UTF8.self))
        }

        // Bound memory for pathological newline-less output without splitting mid-token unnecessarily.
        while buffer.count >= maxLineBytes {
            let splitEnd = safeUTF8CutIndex(in: buffer, limit: maxLineBytes)
            let slice = buffer.subdata(in: buffer.startIndex..<splitEnd)
            buffer.removeSubrange(buffer.startIndex..<splitEnd)
            lines.append(String(decoding: slice, as: UTF8.self))
        }

        return lines
    }

    public mutating func flushRemaining() -> String? {
        guard !buffer.isEmpty else { return nil }
        let remaining = buffer
        buffer.removeAll(keepingCapacity: false)
        return String(decoding: remaining, as: UTF8.self)
    }

    private func safeUTF8CutIndex(in data: Data, limit: Int) -> Data.Index {
        let clamped = min(limit, data.count)
        guard clamped > 0 else { return data.startIndex }
        // Walk back up to 3 bytes if cutting inside a UTF-8 continuation sequence (10xxxxxx).
        var cut = clamped
        var steps = 0
        while cut > 1 && steps < 3 && (data[data.startIndex + cut - 1] & 0b1100_0000) == 0b1000_0000 {
            cut -= 1
            steps += 1
        }
        // Also avoid cutting right after a leading multi-byte starter byte.
        let lead = data[data.startIndex + cut - 1]
        if cut > 1 && (lead & 0b1100_0000) == 0b1100_0000 {
            cut -= 1
        }
        return data.index(data.startIndex, offsetBy: cut)
    }
}

/// Writes sanitized server stdout/stderr lines to `<dataDir>/host-server.log` (0600)
/// with bounded single-generation rotation to `host-server.log.1`.
public final class BoundedLogWriter: @unchecked Sendable {
    public static let defaultMaxBytes = 1_048_576
    public static let logFilename = "host-server.log"
    public static let rotatedFilename = "host-server.log.1"

    public let dataDir: String
    public let logPath: String
    public let rotatedPath: String
    public let maxBytes: Int

    private let lock = NSLock()

    public init(dataDir: String, maxBytes: Int = BoundedLogWriter.defaultMaxBytes) {
        self.dataDir = dataDir
        self.logPath = (dataDir as NSString).appendingPathComponent(Self.logFilename)
        self.rotatedPath = (dataDir as NSString).appendingPathComponent(Self.rotatedFilename)
        self.maxBytes = max(1024, maxBytes)
    }

    public func append(rawText: String) {
        guard !rawText.isEmpty else { return }
        let sanitized = ServerLogSanitizer.sanitize(rawText)
        let bytes = Array(sanitized.utf8)
        guard !bytes.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        appendLocked(bytes)
    }

    private func appendLocked(_ bytes: [UInt8]) {
        do {
            try SingleInstanceLock.ensureSafeDataDirectory(dataDir)
        } catch {
            return
        }

        // Check existing size and rotate before appending if needed.
        var st = stat()
        if lstat(logPath, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFREG else { return }
            if Int(st.st_size) > 0 && Int(st.st_size) + bytes.count > maxBytes {
                rotateLocked()
            }
        } else if errno != ENOENT {
            return
        }

        let fd = open(logPath, O_CREAT | O_APPEND | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return }
        defer { _ = close(fd) }

        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else { return }
        if (opened.st_mode & 0o077) != 0 {
            _ = fchmod(fd, mode_t(0o600))
        }

        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                offset += written
            }
        }
    }

    private func rotateLocked() {
        var existingRotated = stat()
        if lstat(rotatedPath, &existingRotated) == 0 {
            guard (existingRotated.st_mode & S_IFMT) == S_IFREG else { return }
            _ = unlink(rotatedPath)
        }
        if rename(logPath, rotatedPath) == 0 {
            _ = chmod(rotatedPath, mode_t(0o600))
        }
    }
}

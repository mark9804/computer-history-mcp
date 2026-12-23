import Darwin
import Foundation

public enum AdminTokenReader {
    public static let tokenFilename = "admin.token"

    public static func isValidToken(_ token: String) -> Bool {
        let utf8 = token.utf8
        guard utf8.count >= 16, utf8.count <= 128 else { return false }
        return utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || // 0-9
            (b >= 0x41 && b <= 0x5A) || // A-Z
            (b >= 0x61 && b <= 0x7A) || // a-z
            b == 0x5F || b == 0x2D      // _ -
        }
    }

    public static func readToken(dataDir: String) -> String? {
        var dirStat = stat()
        guard lstat(dataDir, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }

        let tokenPath = (dataDir as NSString).appendingPathComponent(Self.tokenFilename)
        let fd = open(tokenPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              (st.st_mode & 0o077) == 0,
              st.st_size > 0,
              st.st_size <= 256 else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: Int(st.st_size))
        defer {
            buffer.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
        }

        let totalCount = buffer.count
        var offset = 0
        while offset < totalCount {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base.advanced(by: offset), raw.count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            offset += n
        }
        guard offset > 0, let rawText = String(bytes: buffer.prefix(offset), encoding: .utf8) else {
            return nil
        }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        return isValidToken(trimmed) ? trimmed : nil
    }

    public static func controlPanelURL(port: UInt16, adminToken: String?) -> URL {
        if let token = adminToken, isValidToken(token),
           let url = URL(string: "http://127.0.0.1:\(port)/#token=\(token)") {
            return url
        }
        return URL(string: "http://127.0.0.1:\(port)/")!
    }
}

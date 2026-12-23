import Darwin
import Foundation

public enum SingleInstanceLockError: Error, Sendable, Equatable, CustomStringConvertible {
    case unsafeDirectory(String)
    case unsafeLockFile(String)
    case ioFailure(String, Int32)

    public var description: String {
        switch self {
        case .unsafeDirectory(let path):
            return "unsafe-directory: \(path)"
        case .unsafeLockFile(let path):
            return "unsafe-lock-file: \(path)"
        case .ioFailure(let operation, let code):
            return "io-failure(\(operation)): errno \(code)"
        }
    }
}

public enum SingleInstanceOutcome: Sendable {
    case acquired(SingleInstanceLock)
    case alreadyRunning(port: UInt16)
}

private struct LockPayload: Codable {
    let pid: Int32
    let port: UInt16
}

/// Non-unlinking POSIX `flock` sentinel with `O_CLOEXEC` so child processes never inherit it.
public final class SingleInstanceLock: @unchecked Sendable {
    public static let lockFilename = "host-app.lock"

    public let lockFilePath: String
    private let stateLock = NSLock()
    private var fd: Int32

    private init(lockFilePath: String, fd: Int32) {
        self.lockFilePath = lockFilePath
        self.fd = fd
    }

    deinit {
        release()
    }

    public func release() {
        stateLock.lock()
        let current = fd
        fd = -1
        stateLock.unlock()

        if current >= 0 {
            _ = flock(current, LOCK_UN)
            _ = close(current)
        }
    }

    public static func acquire(dataDir: String, port: UInt16) throws -> SingleInstanceOutcome {
        try ensureSafeDataDirectory(dataDir)
        let lockPath = (dataDir as NSString).appendingPathComponent(Self.lockFilename)

        var preStat = stat()
        if lstat(lockPath, &preStat) == 0 {
            guard (preStat.st_mode & S_IFMT) == S_IFREG else {
                throw SingleInstanceLockError.unsafeLockFile(lockPath)
            }
        } else if errno != ENOENT {
            throw SingleInstanceLockError.ioFailure("lstat", errno)
        }

        let fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            if errno == ELOOP {
                throw SingleInstanceLockError.unsafeLockFile(lockPath)
            }
            throw SingleInstanceLockError.ioFailure("open", errno)
        }

        var openedStat = stat()
        guard fstat(fd, &openedStat) == 0 else {
            let code = errno
            _ = close(fd)
            throw SingleInstanceLockError.ioFailure("fstat", code)
        }
        guard (openedStat.st_mode & S_IFMT) == S_IFREG else {
            _ = close(fd)
            throw SingleInstanceLockError.unsafeLockFile(lockPath)
        }
        if (openedStat.st_mode & 0o077) != 0 {
            if fchmod(fd, mode_t(0o600)) != 0 {
                let code = errno
                _ = close(fd)
                throw SingleInstanceLockError.ioFailure("fchmod", code)
            }
        }

        var pathStat = stat()
        guard lstat(lockPath, &pathStat) == 0 else {
            let code = errno
            _ = close(fd)
            throw SingleInstanceLockError.ioFailure("lstat-post", code)
        }
        guard (pathStat.st_mode & S_IFMT) == S_IFREG,
              pathStat.st_dev == openedStat.st_dev,
              pathStat.st_ino == openedStat.st_ino else {
            _ = close(fd)
            throw SingleInstanceLockError.unsafeLockFile(lockPath)
        }

        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let lockErr = errno
            if lockErr == EWOULDBLOCK || lockErr == EAGAIN {
                let existingPort = readExistingPort(fd: fd) ?? port
                _ = close(fd)
                return .alreadyRunning(port: existingPort)
            }
            _ = close(fd)
            throw SingleInstanceLockError.ioFailure("flock", lockErr)
        }

        let payload = LockPayload(pid: getpid(), port: port)
        guard let encoded = try? JSONEncoder().encode(payload) else {
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
            throw SingleInstanceLockError.ioFailure("encode", EINVAL)
        }
        var bytes = encoded
        bytes.append(0x0a)

        if ftruncate(fd, 0) != 0 {
            let code = errno
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
            throw SingleInstanceLockError.ioFailure("ftruncate", code)
        }

        let writeOk = bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let written = pwrite(fd, base.advanced(by: offset), raw.count - offset, off_t(offset))
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
        guard writeOk else {
            let code = errno
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
            throw SingleInstanceLockError.ioFailure("pwrite", code)
        }
        _ = fsync(fd)

        return .acquired(SingleInstanceLock(lockFilePath: lockPath, fd: fd))
    }

    public static func ensureSafeDataDirectory(_ dataDir: String) throws {
        guard dataDir.hasPrefix("/") else {
            throw SingleInstanceLockError.unsafeDirectory(dataDir)
        }
        var st = stat()
        if lstat(dataDir, &st) != 0 {
            if errno != ENOENT {
                throw SingleInstanceLockError.ioFailure("lstat-dir", errno)
            }
            do {
                try FileManager.default.createDirectory(
                    atPath: dataDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw SingleInstanceLockError.ioFailure("mkdir", errno)
            }
            guard lstat(dataDir, &st) == 0 else {
                throw SingleInstanceLockError.ioFailure("lstat-dir-post", errno)
            }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw SingleInstanceLockError.unsafeDirectory(dataDir)
        }
        if (st.st_mode & 0o077) != 0 {
            guard chmod(dataDir, mode_t(0o700)) == 0 else {
                throw SingleInstanceLockError.ioFailure("chmod-dir", errno)
            }
        }
    }

    private static func readExistingPort(fd: Int32) -> UInt16? {
        var buffer = [UInt8](repeating: 0, count: 512)
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return pread(fd, base, raw.count, 0)
        }
        guard count > 0 else { return nil }
        let data = Data(buffer.prefix(count))
        guard let decoded = try? JSONDecoder().decode(LockPayload.self, from: data),
              decoded.port >= 1 else {
            return nil
        }
        return decoded.port
    }
}

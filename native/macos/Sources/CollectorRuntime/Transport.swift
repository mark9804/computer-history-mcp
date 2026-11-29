import Foundation
import Darwin
import CollectorCore
import HistoryContract

/// Nonblocking stdout, bounded in frames/bytes/time. Never use FileHandle.write
/// on the control loop: a Host that stops reading cannot pin worker shutdown.
final class BoundedOutput {
    private struct Item { var data: Data; var offset: Int; var observation: Bool }
    private var items: [Item] = []
    private let validator: ContractValidator
    private let clock: CollectorClock
    private var blockedSinceMs: Int64?
    private let outputFD: Int32
    var maxPending = 8
    private(set) var failed = false
    var empty: Bool { items.isEmpty }
    var onPendingStateChanged: (() -> Void)?

    /// Monotonic millisecond deadline when an `EAGAIN`-stalled write will trip
    /// the 250ms stdout backpressure cutoff, aligned to the same `CollectorClock`.
    var backpressureDeadlineMs: Int64? {
        guard !failed, !items.isEmpty, let since = blockedSinceMs else { return nil }
        return since + 250
    }

    init(validator: ContractValidator, outputFD: Int32 = STDOUT_FILENO, clock: CollectorClock = SystemCollectorClock()) {
        self.validator = validator
        self.outputFD = outputFD
        self.clock = clock
        let flags = fcntl(outputFD, F_GETFL)
        if flags >= 0 { _ = fcntl(outputFD, F_SETFL, flags | O_NONBLOCK) }
        signal(SIGPIPE, SIG_IGN)
    }

    func enqueue(_ message: JSONValue) {
        guard !failed else { return }
        guard let data = try? validator.encodeFrame(message) else { failed = true; return }
        let observation = message["type"] == .string("observation")
        let observations = items.filter(\.observation).count
        guard items.count < maxPending + 8, (!observation || observations < maxPending),
              items.reduce(0, { $0 + $1.data.count - $1.offset }) + data.count <= 524_288 else { failed = true; return }
        items.append(Item(data: data, offset: 0, observation: observation))
        flush()
    }

    func discardObservations() {
        // A partially written NDJSON line cannot be retracted without corrupting
        // framing; Host independently rejects its old stamp after revocation.
        items.removeAll { $0.observation && $0.offset == 0 }
        onPendingStateChanged?()
    }

    func flush() {
        guard !failed else { return }
        defer { onPendingStateChanged?() }
        for _ in 0..<8 {
            guard let first = items.first else { blockedSinceMs = nil; return }
            let (written, writeError): (Int, Int32) = first.data.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress, first.offset < bytes.count else { return (0, 0) }
                let n = Darwin.write(outputFD, base.advanced(by: first.offset), bytes.count - first.offset)
                return (n, errno)
            }
            if written > 0 {
                blockedSinceMs = nil; items[0].offset += written
                if items[0].offset == items[0].data.count { items.removeFirst() }
            } else if written < 0 && writeError == EINTR { continue }
            else if written < 0 && (writeError == EAGAIN || writeError == EWOULDBLOCK) {
                let now = clock.monotonicMs
                if let since = blockedSinceMs, now - since >= 250 { failed = true }
                else if blockedSinceMs == nil { blockedSinceMs = now }
                return
            } else { failed = true; return }
        }
    }
}

final class InputFrames {
    private var validator: JSONLValidator
    private let inputFD: Int32
    // Persistent 4 KiB read buffer avoids per-drain heap allocation.
    private var readBuffer = [UInt8](repeating: 0, count: 4096)

    init(_ contract: ContractValidator, inputFD: Int32 = STDIN_FILENO) {
        self.inputFD = inputFD
        validator = JSONLValidator(validator: contract)
        let flags = fcntl(inputFD, F_GETFL)
        if flags >= 0 { _ = fcntl(inputFD, F_SETFL, flags | O_NONBLOCK) }
    }

    /// At most 32 KiB per drain prevents a hostile writer starving lease checks.
    func drain(_ emit: (ValidationResult) -> Void) -> Bool {
        for _ in 0..<8 {
            let count = Darwin.read(inputFD, &readBuffer, readBuffer.count)
            let readError = errno
            if count > 0 { validator.push(Data(readBuffer.prefix(count)), emit: emit) }
            else if count == 0 { validator.finish(emit: emit); return false }
            else if readError == EINTR { continue }
            else if readError == EAGAIN || readError == EWOULDBLOCK { return true }
            else { return false }
        }
        return true
    }
}

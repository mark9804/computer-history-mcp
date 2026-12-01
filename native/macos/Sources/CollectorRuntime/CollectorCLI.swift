import Foundation
import Darwin
import MachO
import HistoryContract
import CollectorCore

public enum CollectorCLI {
    private static func resolveExecutablePath() -> String {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        if size > 0 {
            var buffer = [CChar](repeating: 0, count: Int(size))
            if _NSGetExecutablePath(&buffer, &size) == 0 {
                let path = buffer.withUnsafeBufferPointer { ptr -> String in
                    guard let base = ptr.baseAddress else { return "" }
                    return String(cString: base)
                }
                if !path.isEmpty {
                    return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                }
            }
        }
        return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    }

    public static func run() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let arguments = Array(CommandLine.arguments.dropFirst())
        if SourceNavigationRequest.acceptsArguments(arguments) { return runSourceNavigation() }
        if let action = PermissionAction.parse(arguments) { return runPermissionAction(action) }
        guard let options = CLIOptions.parse(arguments) else { return 64 }
        if options.worker { return runWorker(options) }
        guard let validator = try? ContractValidator() else { return 70 }

        var ownerLock: OwnerLock
        do { ownerLock = try OwnerLock(fixture: options.fixture, fixtureLockId: options.fixtureLock) }
        catch {
            // Preserve legacy behavior: hello precedes lock acquisition failure.
            let output = BoundedOutput(validator: validator)
            output.enqueue(CollectorEngine.helloMessage(instanceId: options.instance, fixture: options.fixture))
            output.flush()
            return 73
        }
        defer { ownerLock.release() }

        let binary = resolveExecutablePath()
        let daemon = CollectorDaemon(
            options: options,
            executable: binary,
            osSessionId: ownerLock.sessionId,
            validator: validator
        )
        daemon.output.enqueue(CollectorEngine.helloMessage(instanceId: options.instance, fixture: options.fixture))
        return daemon.run()
    }
}

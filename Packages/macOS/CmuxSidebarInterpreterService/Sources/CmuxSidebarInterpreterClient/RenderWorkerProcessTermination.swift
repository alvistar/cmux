import Darwin
import Foundation

/// Stops a disposable sidebar worker without allowing a hostile process to
/// survive a render deadline or cancellation. The worker runs untrusted
/// sidebar code, so graceful termination is only a first attempt. If the
/// process is still running, use the pid held by the same `Process` object for
/// an immediate SIGKILL. The `isRunning` check prevents signalling a reused
/// pid after Foundation has reaped the child.
enum RenderWorkerProcessTermination {
    static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        _ = Darwin.kill(pid, SIGKILL)
    }
}

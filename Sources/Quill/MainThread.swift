import Foundation

/// Runs main-actor code from an AppKit/GCD callback (event monitors, timers, main-queue work
/// items and notifications), which are already on the main thread.
///
/// `MainActor.assumeIsolated` is not used for these: its runtime executor check intermittently
/// segfaults in `swift_task_isMainExecutorImpl` on this toolchain/OS pair (seen from global event
/// monitors while Bluetooth audio devices connect). A plain thread check is enough here.
func onMainThread(_ body: @escaping @MainActor () -> Void) {
    guard Thread.isMainThread else {
        DispatchQueue.main.async { onMainThread(body) }
        return
    }
    unsafeBitCast(body, to: (() -> Void).self)()
}

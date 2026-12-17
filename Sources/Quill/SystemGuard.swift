import AppKit

/// Keeps Quill from making a memory-starved Mac worse. Local models pin GPU-wired memory that
/// macOS can't swap out, so when the system reports memory pressure Quill unloads them and
/// falls back to the instant spell checker until pressure returns to normal.
@MainActor
enum SystemGuard {
    // Plain flags read from the AX queue too; a stale read only delays one poll.
    nonisolated(unsafe) private(set) static var isLowMemory = false
    /// While dictating, grammar checks wait so the two don't compete for the GPU.
    static var onDictationChange: ((Bool) -> Void)?
    static var isDictating = false {
        didSet { if oldValue != isDictating { onDictationChange?(isDictating) } }
    }
    /// ⌃⌥⌘P: everything off (underlines, dictation, models unloaded) until pressed again.
    nonisolated(unsafe) private(set) static var isPaused = false

    static func togglePause() {
        isPaused.toggle()
        Log.system.notice("paused=\(isPaused)")
        if isPaused { freeMemory() }
        onChange?()
    }

    static func freeMemory() {
        ModelCatalog.shared.unloadAll()
        WhisperTranscriber.shared.stop()
    }
    static var onChange: (() -> Void)?

    private static var source: DispatchSourceMemoryPressure?
    private static var sustainedWarning: Timer?
    /// Brief warnings are routine on a busy Mac and clear within seconds; unloading the model for
    /// each one only causes a cold start on the next check. Act on critical pressure right away,
    /// and on a warning only once it has lasted this long.
    static let warningGrace: TimeInterval = 60
    /// Loading the model on its own puts a 16–18 GB Mac into "warning" (free memory drops to ~25–30%),
    /// so a warning alone would make Quill unload its own model, reload it when pressure clears,
    /// and loop. During a sustained warning, act only once free memory falls below this.
    static let lowFreePercent = 15

    /// Free memory as macOS reports it (the "free percentage" from `memory_pressure`).
    static var freePercent: Int? {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0) == 0 ? Int(level) : nil
    }

    static func start() {
        let s = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        s.setEventHandler {
            let event = s.data
            onMainThread {
                if event.contains(.critical) {
                    setLowMemory(true)
                } else if event.contains(.warning) {
                    // Stay low when stepping down from critical; otherwise watch free memory.
                    guard !isLowMemory, sustainedWarning == nil else { return }
                    Log.system.notice("memory pressure warning (\(freePercent ?? -1)% free); pausing AI checks if it lasts \(Int(warningGrace))s below \(lowFreePercent)% free")
                    let started = Date()
                    // The pressure source only reports level changes, so check free memory periodically.
                    sustainedWarning = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
                        onMainThread {
                            guard Date().timeIntervalSince(started) >= warningGrace, let free = freePercent,
                                  free < lowFreePercent else { return }
                            sustainedWarning?.invalidate()
                            sustainedWarning = nil
                            setLowMemory(true)
                        }
                    }
                } else {
                    sustainedWarning?.invalidate()
                    sustainedWarning = nil
                    setLowMemory(false)
                }
            }
        }
        s.resume()
        source = s
    }

    private static func setLowMemory(_ low: Bool) {
        guard low != isLowMemory else { return }
        isLowMemory = low
        Log.system.notice("memory pressure low=\(low)")
        if low { freeMemory() }
        onChange?()
    }
}

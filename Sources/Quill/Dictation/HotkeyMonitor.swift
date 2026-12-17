import AppKit
import Carbon.HIToolbox

/// Watches the dictation key the way Wispr Flow does:
///  - hold → push-to-talk, release to finish
///  - double-tap → hands-free; tap again to finish
///  - add ⌃ Control while holding (or double-tapping) → Command Mode
///  - Esc → cancel
/// Recording starts on key-down so the first word is never lost; a lone short tap is discarded.
@MainActor
final class HotkeyMonitor {
    enum Event { case begin, finish, cancel, becomeHandsFree, becomeCommand }
    var onEvent: ((Event) -> Void)?
    var key: DictationKey = .fn

    private var monitors: [Any] = []
    private var isDown = false
    private var downAt = Date.distantPast
    private var lastTapAt = Date.distantPast
    private var active = false
    private var handsFree = false
    private var tapTimeout: DispatchWorkItem?

    private static let tapMax: TimeInterval = 0.3
    private static let doubleTapWindow: TimeInterval = 0.5

    func start() {
        let flags: (NSEvent) -> Void = { [weak self] e in onMainThread { self?.flagsChanged(e) } }
        let keys: (NSEvent) -> Void = { [weak self] e in onMainThread { self?.keyDown(e) } }
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keys) as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { e in flags(e); return e } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in keys(e); return e } as Any)
    }

    /// The controller finished or cancelled on its own (e.g. time limit, error).
    func reset() {
        active = false
        handsFree = false
        tapTimeout?.cancel()
    }

    private var commandFlag: NSEvent.ModifierFlags { key == .rightControl ? .option : .control }

    private func isKeyDown(_ e: NSEvent) -> Bool? {
        guard e.keyCode == key.keyCode else { return nil }
        switch key {
        case .fn: return e.modifierFlags.contains(.function)
        case .rightOption: return e.modifierFlags.contains(.option)
        case .rightCommand: return e.modifierFlags.contains(.command)
        case .rightControl: return e.modifierFlags.contains(.control)
        }
    }

    private func flagsChanged(_ e: NSEvent) {
        guard DictationStore.shared.data.enabled, !SystemGuard.isPaused else { return }
        // Command modifier pressed while recording → switch to Command Mode.
        if active, e.keyCode != key.keyCode, e.modifierFlags.contains(commandFlag) {
            onEvent?(.becomeCommand)
        }
        guard let down = isKeyDown(e), down != isDown else { return }
        isDown = down
        let now = Date()
        if down {
            downAt = now
            if active && handsFree {
                onEvent?(.finish)
                reset()
            } else if !active {
                tapTimeout?.cancel()
                active = true
                onEvent?(.begin)
                if e.modifierFlags.contains(commandFlag) { onEvent?(.becomeCommand) }
            } else {
                // Second press of a double-tap while we were waiting to see if it was one.
                tapTimeout?.cancel()
            }
        } else {
            guard active, !handsFree else { return }
            let held = now.timeIntervalSince(downAt)
            if held >= Self.tapMax {
                onEvent?(.finish)
                reset()
                return
            }
            // A short tap: either the first half of a double-tap, or a stray tap to discard.
            if now.timeIntervalSince(lastTapAt) < Self.doubleTapWindow {
                handsFree = true
                lastTapAt = .distantPast
                onEvent?(.becomeHandsFree)
            } else {
                lastTapAt = now
                let w = DispatchWorkItem { [weak self] in
                    onMainThread {
                        guard let self, self.active, !self.handsFree, !self.isDown else { return }
                        Log.dictation.info("cancel: single short tap")
                        self.onEvent?(.cancel)
                        self.reset()
                    }
                }
                tapTimeout = w
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.doubleTapWindow, execute: w)
            }
        }
    }

    private func keyDown(_ e: NSEvent) {
        guard active else { return }
        if e.keyCode == UInt16(kVK_Escape) {
            onEvent?(.cancel); reset(); return
        }
        // fn + another key early on is a shortcut (fn+arrow, fn+F-key…), not dictation.
        if isDown, !handsFree, Date().timeIntervalSince(downAt) < 0.6 {
            Log.dictation.info("cancel: another key pressed with the dictation key")
            onEvent?(.cancel); reset()
        }
    }
}

/// System-wide ⌥+digit hotkeys for Transforms. Carbon hot keys swallow the keystroke, so the
/// target app doesn't also receive "¡", "™", …
@MainActor
final class TransformHotkeys {
    static let shared = TransformHotkeys()
    var onTrigger: ((Int) -> Void)?
    private var refs: [EventHotKeyRef] = []
    private var handlerInstalled = false

    private static let digitKeyCodes: [Int: Int] = [1: kVK_ANSI_1, 2: kVK_ANSI_2, 3: kVK_ANSI_3, 4: kVK_ANSI_4,
                                                    5: kVK_ANSI_5, 6: kVK_ANSI_6, 7: kVK_ANSI_7, 8: kVK_ANSI_8, 9: kVK_ANSI_9]

    /// Hot key id for the global pause shortcut (⌃⌥⌘P).
    static let pauseID = 100

    func register(slots: [Int]) {
        installHandler()
        for r in refs { UnregisterEventHotKey(r) }
        refs.removeAll()
        var pauseRef: EventHotKeyRef?
        let pid = EventHotKeyID(signature: OSType(0x5155_4C4C), id: UInt32(Self.pauseID))
        if RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(cmdKey | optionKey | controlKey), pid,
                               GetApplicationEventTarget(), 0, &pauseRef) == noErr, let pauseRef {
            refs.append(pauseRef)
        }
        for slot in Set(slots) {
            guard let code = Self.digitKeyCodes[slot] else { continue }
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x5155_4C4C), id: UInt32(slot))  // 'QULL'
            if RegisterEventHotKey(UInt32(code), UInt32(optionKey), id, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                refs.append(ref)
            }
        }
    }

    private func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let slot = Int(id.id)
            DispatchQueue.main.async { onMainThread { TransformHotkeys.shared.onTrigger?(slot) } }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

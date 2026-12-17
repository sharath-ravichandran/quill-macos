import AppKit
import ApplicationServices

struct PasteSnapshot: Equatable {
    let text: String
    let selection: NSRange?
    let characterCount: Int?

    func changed(to other: PasteSnapshot) -> Bool {
        if text != other.text { return true }
        if let selection, let next = other.selection, selection != next { return true }
        if let characterCount, let next = other.characterCount, characterCount != next { return true }
        return false
    }
}

/// Only use actual text controls as evidence of failure. Electron often exposes
/// an AXGroup or AXWebArea whose value stays empty through a successful paste.
struct PasteField {
    let element: AXUIElement
    let before: PasteSnapshot

    static func isTextInput(_ element: AXUIElement) -> Bool {
        let role = AX.string(element, kAXRoleAttribute) ?? ""
        guard role != "AXSecureTextField", AX.string(element, kAXSubroleAttribute) != "AXSecureTextField" else { return false }
        return ["AXTextArea", "AXTextField", "AXComboBox"].contains(role)
            || AX.isSettable(element, kAXSelectedTextAttribute)
    }

    private static func read(_ element: AXUIElement) -> PasteSnapshot? {
        guard let value = AX.string(element, kAXValueAttribute) else { return nil }
        return PasteSnapshot(text: value, selection: AX.range(element, kAXSelectedTextRangeAttribute),
                             characterCount: AX.int(element, kAXNumberOfCharactersAttribute))
    }

    init?(_ element: AXUIElement) {
        guard Self.isTextInput(element), let snapshot = Self.read(element) else { return nil }
        self.element = element
        before = snapshot
    }

    func unchanged() -> Bool {
        guard let current = Self.read(element) else { return false }
        return !before.changed(to: current)
    }
}

// Some editors never update their Accessibility value. Supply the string
// on demand so a pasteboard read also counts as evidence of delivery.
final class DictationPaste: NSObject, NSPasteboardItemDataProvider {
    private let text: String
    private let lock = NSLock()
    private var requested = false

    init(_ text: String) { self.text = text }

    func write(to board: NSPasteboard) -> Bool {
        let item = NSPasteboardItem()
        return item.setDataProvider(self, forTypes: [.string]) && board.writeObjects([item])
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        if item.setString(text, forType: type) {
            lock.withLock { requested = true }
        }
    }

    func needsFallback(fieldChanged: Bool) -> Bool {
        !fieldChanged && lock.withLock { !requested }
    }
}

@MainActor
enum Paster {
    typealias SavedItems = [[NSPasteboard.PasteboardType: Data]]
    private static var pending: (count: Int, saved: SavedItems)?

    /// Keep the original clipboard across back-to-back Quill pastes.
    private static func snapshot(_ board: NSPasteboard) -> SavedItems {
        if let pending, board.changeCount == pending.count { return pending.saved }
        return (board.pasteboardItems ?? []).map { item in
            var data: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { data[type] = item.data(forType: type) }
            return data
        }
    }

    static func paste(_ text: String, pid: pid_t? = nil, field: PasteField? = nil,
                      onKept: (() -> Void)? = nil) {
        let board = NSPasteboard.general
        let saved = snapshot(board)
        board.clearContents()
        let delivery = onKept == nil ? nil : DictationPaste(text)
        let written = delivery?.write(to: board) ?? board.setString(text, forType: .string)
        guard written else {
            restore(saved, to: board)
            pending = nil
            return
        }
        let count = board.changeCount
        pending = (count, saved)

        func keepForManualPaste() {
            guard board.changeCount == count else { return }
            // Materialize the promised string so it survives quitting Quill.
            board.clearContents()
            if board.setString(text, forType: .string) { onKept?() }
        }

        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            pending = nil
            keepForManualPaste()
            return
        }
        for event in [down, up] {
            event.flags = .maskCommand
            if let pid { event.postToPid(pid) }
            else { event.post(tap: .cghidEventTap) }
        }

        Task { @MainActor in
            defer { if pending?.count == count { pending = nil } }
            // Some inputs clear immediately after accepting text. Remember even
            // transient changes, but give slow web editors time to catch up.
            var unchanged = delivery != nil
            for delay in [120, 330, 350] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard board.changeCount == count else { return }
                if unchanged { unchanged = field?.unchanged() ?? true }
            }
            if unchanged && delivery?.needsFallback(fieldChanged: false) == true {
                try? await Task.sleep(for: .milliseconds(700))
                guard board.changeCount == count else { return }
                unchanged = field?.unchanged() ?? true
            }
            guard board.changeCount == count else { return }
            if delivery?.needsFallback(fieldChanged: !unchanged) == true {
                keepForManualPaste()
                return
            }
            restore(saved, to: board)
        }
    }

    private static func restore(_ saved: SavedItems, to board: NSPasteboard) {
        let items = saved.map { data in
            let item = NSPasteboardItem()
            for (type, bytes) in data { item.setData(bytes, forType: type) }
            return item
        }
        board.clearContents()
        if !items.isEmpty { board.writeObjects(items) }
    }
}

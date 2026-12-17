import AppKit
import ApplicationServices

/// Writes replacements back into another app's text field.
///
/// First choice is the AX API (select the range, then set the selected text) — invisible and
/// keeps the clipboard untouched. Apps that ignore that (many web editors) get a fallback:
/// select via AX, then paste with ⌘V and restore the clipboard.
@MainActor
enum TextReplacer {
    enum Result { case replaced, pasted, failed }

    @discardableResult
    static func replace(_ range: NSRange, expecting original: String, with replacement: String,
                        in el: AXUIElement, pid: pid_t) -> Result {
        guard let text = AX.string(el, kAXValueAttribute) else { return .failed }
        let ns = text as NSString
        guard let target = locate(original, near: range, in: ns) else { return .failed }

        guard AX.setRange(el, kAXSelectedTextRangeAttribute, target) else { return paste(replacement, pid: pid, el: el, range: target) }
        let expected = ns.replacingCharacters(in: target, with: replacement)
        if AX.set(el, kAXSelectedTextAttribute, replacement as CFString),
           AX.string(el, kAXValueAttribute) == expected {
            return .replaced
        }
        // Some apps accepted the call but did nothing; make sure the range is still selected.
        if AX.string(el, kAXValueAttribute) == text {
            return paste(replacement, pid: pid, el: el, range: target)
        }
        return .replaced
    }

    /// Replaces the whole value (used for rewrites).
    @discardableResult
    static func replaceAll(with newText: String, in el: AXUIElement, pid: pid_t) -> Result {
        guard let text = AX.string(el, kAXValueAttribute) else { return .failed }
        let all = NSRange(location: 0, length: (text as NSString).length)
        return replace(all, expecting: text, with: newText, in: el, pid: pid)
    }

    /// The text may have moved since we analysed it; find `original` at or near `range`.
    nonisolated static func locate(_ original: String, near range: NSRange, in ns: NSString) -> NSRange? {
        if range.end <= ns.length, ns.substring(with: range) == original { return range }
        let start = max(0, range.location - 200)
        guard start < ns.length, !original.isEmpty else { return nil }
        let window = NSRange(location: start, length: min(ns.length - start, range.length + 400))
        let match = ns.range(of: original, options: [], range: window)
        guard match.location != NSNotFound else { return nil }
        // A stale card must not edit a different occurrence of a repeated word.
        let rest = NSRange(location: match.end, length: window.end - match.end)
        return ns.range(of: original, options: [], range: rest).location == NSNotFound ? match : nil
    }

    private static func paste(_ s: String, pid: pid_t, el: AXUIElement, range: NSRange) -> Result {
        guard AX.range(el, kAXSelectedTextRangeAttribute) == range ||
                AX.setRange(el, kAXSelectedTextRangeAttribute, range) else { return .failed }
        Paster.paste(s, pid: pid)
        return .pasted
    }
}

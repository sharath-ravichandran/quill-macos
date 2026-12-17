import AppKit
import ApplicationServices

/// A text input in another app that Quill is currently attached to.
struct FocusedField {
    let element: AXUIElement
    let pid: pid_t
    let bundleID: String
    var text: String
    var selection: NSRange?
    var visibleRange: NSRange?
}

/// Where the focused field and its underlines are on screen (AX coordinates).
struct FieldGeometry {
    let frame: CGRect
    let placed: [PlacedIssue]
}

/// One poll's result, delivered on the main thread.
struct FocusSnapshot {
    var field: FocusedField?
    var focusChanged: Bool
    var textChanged: Bool
    var geometry: FieldGeometry?
}

/// Finds the focused, editable text element in the frontmost app and tracks its text and
/// underline geometry.
///
/// Every Accessibility call runs on a private background queue, never the main thread: AX calls
/// are synchronous IPC answered on the *target app's* main thread, so they must be few, cheap and
/// short-timeout or they slow down the app the user is typing in. Each poll reads only cheap
/// attributes (focused element, character count, selection) and fetches the full text only when
/// those change. Polling backs off for apps that answer slowly.
final class FocusTracker {
    var onSnapshot: ((FocusSnapshot) -> Void)?

    private let queue = DispatchQueue(label: "quill.ax", qos: .userInitiated)
    private var timer: DispatchSourceTimer?

    // Main → queue inputs (guarded by `lock`).
    private let lock = NSLock()
    private var frontmost: (pid: pid_t, bundleID: String?, url: URL?)?
    private var enabled = true
    private var issues: [Issue] = []
    private var layoutDirty = false

    // Queue-only state.
    private var element: AXUIElement?
    private var elementPID: pid_t = 0
    private var lastText = ""
    private var lastCount = -1
    private var lastSelection: NSRange?
    private var lastFullRead = Date.distantPast
    private var lastLayout = Date.distantPast
    private var interval: TimeInterval = FocusTracker.baseInterval
    private var slowPolls = 0
    private var lastPollPID: pid_t?
    private var lastBrowserCheck = Date.distantPast
    private var pausedPIDs: [pid_t: Date] = [:]
    /// When each app was first seen; accessibility is (re-)requested during its first seconds,
    /// because an app that is still launching ignores the request.
    private var accessibilityFirstSeen: [pid_t: Date] = [:]
    /// Last time a browser's accessibility flag was checked after its first seconds.
    private var accessibilityChecked: [pid_t: Date] = [:]

    private static let baseInterval: TimeInterval = 0.3
    private static let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox"]
    private static let chromiumBrowsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "com.brave.Browser", "com.microsoft.edgemac",
        "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]
    /// Texts longer than this are documents we don't try to attach to.
    static let maxLength = 20_000

    @MainActor
    func start() {
        // Global AX timeout: a busy app must never stall us (or itself) for the default 6 s.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
        updateFrontmost(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            self?.updateFrontmost(n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }
        scheduleTimer()
    }

    func setEnabled(_ on: Bool) {
        lock.lock(); enabled = on; lock.unlock()
        queue.async { [weak self] in self?.poll() }
    }

    /// The underlines to lay out (called whenever the analyzer's issues change).
    func setIssues(_ new: [Issue]) {
        lock.lock(); issues = new; layoutDirty = true; lock.unlock()
        queue.async { [weak self] in self?.poll() }
    }

    /// Re-read the focused field right away (e.g. after Quill edited it).
    func refreshNow() {
        queue.async { [weak self] in
            self?.lastFullRead = .distantPast
            self?.poll()
        }
    }

    private func updateFrontmost(_ app: NSRunningApplication?) {
        lock.lock()
        frontmost = app.map { ($0.processIdentifier, $0.bundleIdentifier, $0.bundleURL) }
        lock.unlock()
        queue.async { [weak self] in self?.poll() }
    }

    private func scheduleTimer() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    // MARK: Polling (queue only)

    private func poll() {
        let started = Date()
        lock.lock()
        let app = frontmost, on = enabled && Settings.shared.enabled && !SystemGuard.isPaused, currentIssues = issues
        var needsLayout = layoutDirty
        layoutDirty = false
        lock.unlock()

        if lastPollPID != app?.pid {
            lastPollPID = app?.pid
            slowPolls = 0
        }
        var snap = FocusSnapshot(field: nil, focusChanged: false, textChanged: false, geometry: nil)
        let field = on ? readField(app: app) : nil

        if let field {
            let same = element.map { CFEqual($0, field.element) } ?? false
            snap.focusChanged = !same
            snap.textChanged = !same || field.text != lastText
            element = field.element
            elementPID = field.pid
            lastText = field.text
            snap.field = field
            if snap.textChanged { needsLayout = true }
            // Geometry follows scrolling and window moves; refresh it at most ~3×/s.
            if needsLayout || (!currentIssues.isEmpty && started.timeIntervalSince(lastLayout) > 0.35) {
                snap.geometry = Self.layout(field: field, issues: snap.textChanged ? [] : currentIssues)
                if Self.chromiumBrowsers.contains(field.bundleID), !currentIssues.isEmpty,
                   !snap.textChanged, started.timeIntervalSince(lastBrowserCheck) > 5 {
                    lastBrowserCheck = started
                    let placed = snap.geometry?.placed.count ?? 0
                    Log.ax.info("browser layout: issues=\(currentIssues.count, privacy: .public) placed=\(placed, privacy: .public)")
                }
                lastLayout = started
            } else if snap.focusChanged {
                snap.geometry = Self.layout(field: field, issues: [])
            }
        } else if element != nil {
            element = nil
            lastText = ""; lastCount = -1; lastSelection = nil
            snap.focusChanged = true
        } else {
            adapt(started)
            return
        }

        adapt(started)
        let s = snap
        DispatchQueue.main.async { [weak self] in self?.onSnapshot?(s) }
    }

    /// Slow down for apps that answer AX slowly; pause entirely for one that keeps timing out.
    private func adapt(_ started: Date) {
        let took = Date().timeIntervalSince(started)
        let old = interval
        if took > 0.15 {
            slowPolls += 1
            interval = min(1.5, interval * 2)
            Log.ax.info("slow poll \(Int(took * 1000))ms pid=\(self.elementPID) → interval \(self.interval)s")
            if slowPolls >= 6, let elementPID = lastPollPID {
                pausedPIDs[elementPID] = Date().addingTimeInterval(60)
                Log.ax.error("pausing pid \(self.elementPID) for 60s: accessibility keeps answering slowly")
                slowPolls = 0
            }
        } else if took < 0.05 {
            slowPolls = max(0, slowPolls - 1)
            interval = max(Self.baseInterval, interval / 2)
        }
        if interval != old { scheduleTimer() }
    }

    private func readField(app: (pid: pid_t, bundleID: String?, url: URL?)?) -> FocusedField? {
        guard let app, let bundleID = app.bundleID, !Settings.shared.isExcluded(bundleID) else { return nil }
        if let until = pausedPIDs[app.pid], until > Date() { return nil }
        let appEl = AXUIElementCreateApplication(app.pid)
        enableAccessibilityIfNeeded(appEl, pid: app.pid, bundleID: bundleID, url: app.url)

        let browser = Self.chromiumBrowsers.contains(bundleID)
        guard let focused = AX.element(appEl, kAXFocusedUIElementAttribute) else { return nil }
        var el = focused
        // Chromium may focus a descendant of a rich-text editor. Stay inside
        // its ancestor chain and never promote the page itself to an editor.
        if browser, let role = AX.string(focused, kAXRoleAttribute),
           ["AXStaticText", "AXGroup", "AXParagraph"].contains(role) {
            var node = focused
            for _ in 0..<6 {
                guard let parent = AX.element(node, kAXParentAttribute),
                      let parentRole = AX.string(parent, kAXRoleAttribute),
                      ["AXGroup", "AXParagraph", "AXTextArea"].contains(parentRole) else { break }
                if parentRole == "AXTextArea" { el = parent; break }
                node = parent
            }
        }
        let same = element.map { CFEqual($0, el) } ?? false
        if !same {
            guard Self.isEditableText(el) else { return nil }
            lastCount = -1; lastSelection = nil; lastFullRead = .distantPast
        }

        // Cheap change detection: character count + selection. Full text only when they move
        // (or every 2 s, to catch same-length replacements).
        let count = AX.int(el, kAXNumberOfCharactersAttribute)
        let selection = AX.range(el, kAXSelectedTextRangeAttribute)
        let now = Date()
        var text = lastText
        if !same || count == nil || count != lastCount || selection != lastSelection || now.timeIntervalSince(lastFullRead) > (browser ? 0.6 : 2) {
            if let c = count, c > Self.maxLength { return nil }
            guard let value = AX.string(el, kAXValueAttribute), value.utf16.count <= Self.maxLength else { return nil }
            text = Self.isPlaceholder(value, labels: [AX.string(el, kAXPlaceholderValueAttribute),
                                                      AX.string(el, kAXDescriptionAttribute),
                                                      AX.string(el, kAXTitleAttribute)]) ? "" : value
            lastFullRead = now
        }
        lastCount = count ?? -1
        lastSelection = selection
        return FocusedField(element: el, pid: app.pid, bundleID: bundleID, text: text, selection: selection,
                            visibleRange: text.utf16.count > 2000 ? AX.range(el, kAXVisibleCharacterRangeAttribute) : nil)
    }

    /// Some web apps (Teams, Slack…) report their grey placeholder ("Type a message") as the
    /// field's value while it's empty. A value identical to the field's placeholder/label is empty.
    nonisolated static func isPlaceholder(_ value: String, labels: [String?]) -> Bool {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return false }
        return labels.contains { $0?.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(v) == .orderedSame }
    }

    static func isEditableText(_ el: AXUIElement) -> Bool {
        let role = AX.string(el, kAXRoleAttribute) ?? ""
        let subrole = AX.string(el, kAXSubroleAttribute) ?? ""
        if subrole == "AXSecureTextField" || role == "AXSecureTextField" { return false }
        // Search boxes and browser address bars aren't prose.
        if subrole == "AXSearchField" { return false }
        if role == "AXTextField" {
            let label = [AX.string(el, kAXIdentifierAttribute), AX.string(el, kAXDescriptionAttribute),
                         AX.string(el, kAXPlaceholderValueAttribute)].compactMap { $0?.lowercased() }.joined(separator: " ")
            if label.contains("address") || label.contains("search") || label.contains("url") { return false }
        }
        if Self.textRoles.contains(role) { return true }
        // Web contenteditable regions and custom editors expose a settable string value.
        return AX.isSettable(el, kAXValueAttribute) && AX.value(el, kAXValueAttribute) is String
    }

    /// Chromium and Electron only build their accessibility tree when asked. Electron honours
    /// AXManualAccessibility; Chrome-family browsers only respond to AXEnhancedUserInterface (verified
    /// by the self-test: a cold Chrome exposes no focused element with AXManualAccessibility alone).
    /// After the first seconds, a browser is re-checked every few seconds: one that was still starting
    /// up (or reset the flag) would otherwise stay invisible to Quill until Quill restarted.
    private func enableAccessibilityIfNeeded(_ appEl: AXUIElement, pid: pid_t, bundleID: String, url: URL?) {
        let now = Date()
        let first = accessibilityFirstSeen[pid] ?? now
        accessibilityFirstSeen[pid] = first
        if now.timeIntervalSince(first) >= 15 {
            guard Self.chromiumBrowsers.contains(bundleID),
                  now.timeIntervalSince(accessibilityChecked[pid] ?? .distantPast) > 5 else { return }
            accessibilityChecked[pid] = now
            guard AX.bool(appEl, "AXEnhancedUserInterface") != true else { return }
            Log.ax.notice("re-enabling accessibility in \(bundleID, privacy: .public)")
        }
        let isElectron = url.map {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
        } ?? false
        if Self.chromiumBrowsers.contains(bundleID) || isElectron {
            AX.set(appEl, "AXManualAccessibility", kCFBooleanTrue)
        }
        if Self.chromiumBrowsers.contains(bundleID) {
            AX.set(appEl, "AXEnhancedUserInterface", kCFBooleanTrue)
        }
    }

    // MARK: Geometry (queue only)

    /// Field frame and one underline rect per visual line of each issue. Capped so a field full
    /// of issues can't flood the target app with AX requests.
    static func layout(field: FocusedField, issues: [Issue]) -> FieldGeometry? {
        guard let frame = visibleFrame(of: field.element) else { return nil }
        var placed: [PlacedIssue] = []
        let visible = field.visibleRange
        // Built only if the field itself can't measure its text (see `textRuns`).
        var runs: [TextRun]?
        for issue in issues {
            if placed.count >= 40 { break }
            if let v = visible, v.length > 0, !issue.range.overlaps(v) { continue }
            var measure: (NSRange) -> CGRect? = { AX.bounds(of: $0, in: field.element) }
            if measure(issue.range) == nil {
                if runs == nil { runs = Self.textRuns(in: field.element, text: field.text) }
                let r = runs!
                guard !r.isEmpty else { continue }
                measure = { Self.bounds(of: $0, runs: r) }
            }
            let rects = lineRects(for: issue, measure: measure).compactMap { r -> CGRect? in
                let clipped = r.intersection(frame.insetBy(dx: -2, dy: -2))
                return clipped.isNull || clipped.width < 1 ? nil : clipped
            }
            if !rects.isEmpty { placed.append(PlacedIssue(issue: issue, rects: rects)) }
        }
        return FieldGeometry(frame: frame, placed: placed)
    }

    /// A text node inside the field and where its text sits in the field's value.
    struct TextRun {
        let element: AXUIElement
        let range: NSRange
    }

    /// Some web editors (Teams on the web, in Chromium) answer `AXBoundsForRange` on the field with
    /// an empty rect at x=0, while the AXStaticText nodes inside the field measure correctly. Walk
    /// those nodes in document order and locate each one's text in the field's value.
    static func matchRun(_ run: String, in text: NSString, from cursor: Int) -> NSRange? {
        guard !run.isEmpty, cursor >= 0, cursor < text.length else { return nil }
        let search = NSRange(location: cursor, length: text.length - cursor)
        let literal = text.range(of: run, options: .literal, range: search)
        if literal.location == cursor { return literal }
        // Chromium exposes nonbreaking spaces in static nodes and ordinary
        // spaces in AXValue. Both occupy one UTF-16 unit.
        let spaces = "\u{00a0}"
        if run.contains(spaces) || text.range(of: spaces, options: [], range: search).location != NSNotFound {
            let flat = text.replacingOccurrences(of: spaces, with: " ") as NSString
            let match = flat.range(of: run.replacingOccurrences(of: spaces, with: " "), options: .literal, range: search)
            if match.location != NSNotFound { return match }
        }
        return literal.location == NSNotFound ? nil : literal
    }

    static func textRuns(in el: AXUIElement, text: String) -> [TextRun] {
        let ns = text as NSString
        var runs: [TextRun] = []
        var cursor = 0, visited = 0
        func walk(_ e: AXUIElement, depth: Int) {
            guard depth < 10, let kids = AX.value(e, kAXChildrenAttribute) as? [AXUIElement] else { return }
            for kid in kids {
                visited += 1
                guard visited < 400, cursor < ns.length else { return }
                if AX.string(kid, kAXRoleAttribute) == "AXStaticText" {
                    guard let s = AX.string(kid, kAXValueAttribute), !s.isEmpty else { continue }
                    guard let found = matchRun(s, in: ns, from: cursor) else { continue }
                    runs.append(TextRun(element: kid, range: found))
                    cursor = found.end
                } else {
                    walk(kid, depth: depth + 1)
                }
            }
        }
        walk(el, depth: 0)
        return runs
    }

    /// Bounds of a field range measured through its text runs (union of the pieces).
    static func bounds(of range: NSRange, runs: [TextRun]) -> CGRect? {
        var out: CGRect?
        for run in runs where run.range.overlaps(range) {
            let start = max(range.location, run.range.location), end = min(range.end, run.range.end)
            guard let r = AX.bounds(of: NSRange(location: start - run.range.location, length: end - start), in: run.element) else { continue }
            out = out.map { $0.union(r) } ?? r
        }
        return out
    }

    private static func lineRects(for issue: Issue, measure: (NSRange) -> CGRect?) -> [CGRect] {
        guard let whole = measure(issue.range) else { return [] }
        // A range that wraps returns the bounding box of both lines; split by word in that case.
        guard whole.height > 28,
              let first = measure(NSRange(location: issue.range.location, length: 1)),
              whole.height > first.height * 1.6 else { return [whole] }
        var rects: [CGRect] = []
        let ns = issue.original as NSString
        var loc = 0
        for word in issue.original.components(separatedBy: " ").prefix(12) {
            let len = (word as NSString).length
            defer { loc += len + 1 }
            guard len > 0, loc + len <= ns.length,
                  let r = measure(NSRange(location: issue.range.location + loc, length: len)) else { continue }
            if let last = rects.last, abs(last.midY - r.midY) < r.height / 2 {
                rects[rects.count - 1] = last.union(r)
            } else {
                rects.append(r)
            }
        }
        return rects
    }

    /// The field's frame clipped to its scroll view and window.
    static func visibleFrame(of el: AXUIElement) -> CGRect? {
        guard var frame = AX.frame(el), frame.width > 4, frame.height > 4 else { return nil }
        if let parent = AX.element(el, kAXParentAttribute), AX.string(parent, kAXRoleAttribute) == "AXScrollArea",
           let f = AX.frame(parent) {
            frame = frame.intersection(f)
        }
        if let win = AX.element(el, kAXWindowAttribute), let wf = AX.frame(win) {
            frame = frame.intersection(wf)
        }
        return frame.isNull || frame.width < 4 || frame.height < 4 ? nil : frame
    }
}

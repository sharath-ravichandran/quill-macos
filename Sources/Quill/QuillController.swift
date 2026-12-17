import AppKit
import SwiftUI

/// Wires focus tracking, analysis, the underline overlay, the badge and the panels together.
@MainActor
final class QuillController {
    private let tracker = FocusTracker()
    let analyzer = Analyzer()
    let overlay = OverlayController()
    let badge = BadgeWindow()
    let card = FloatingPanel()
    let assistant = FloatingPanel()
    let assistantModel = AssistantModel()

    private var cardIssueID: String?
    private var pendingShow: DispatchWorkItem?
    private var pendingHide: DispatchWorkItem?
    private var monitors: [Any] = []
    private var busy = false

    /// Latest focused field reported by the tracker.
    private(set) var current: FocusedField?

    func start() {
        tracker.onSnapshot = { [weak self] snap in self?.handle(snap) }
        analyzer.onUpdate = { [weak self] in self?.analysisChanged() }
        badge.badge.onClick = { [weak self] in self?.toggleAssistant() }
        SystemGuard.onDictationChange = { [weak self] active in
            if active { self?.analyzer.cancelCheck() }
            else { self?.analyzer.resume() }
        }
        SystemGuard.onChange = { [weak self] in self?.systemStateChanged() }
        ModelCatalog.shared.onWritingModelChange = { [weak self] in self?.recheck() }
        wireAssistant()

        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            onMainThread { self?.mouseMoved() }
        } as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            onMainThread { self?.mouseDown() }
        } as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            onMainThread { if e.keyCode == 53 { self?.hidePanels() } }  // Esc
        } as Any)
        tracker.setEnabled(Settings.shared.enabled)
        tracker.start()
    }

    func setEnabled(_ on: Bool) {
        Settings.shared.enabled = on
        tracker.setEnabled(on)
    }

    func recheck() { analyzer.recheckAll() }

    // MARK: Focus & text

    private func handle(_ snap: FocusSnapshot) {
        if snap.focusChanged {
            hidePanels()
            analyzer.reset()
        }
        current = snap.field
        guard let field = snap.field else {
            overlay.hide(); badge.orderOut(nil)
            return
        }
        analyzer.update(text: field.text, selection: field.selection, visibleRange: field.visibleRange)
        if let g = snap.geometry { overlay.apply(g, current: analyzer.issues) }
        renderChrome()
        // Don't rely solely on mouse-moved events (one can be missed): re-check while a card is up.
        if card.isVisible { hoverCheck(NSEvent.mouseLocation) }
    }

    /// Memory pressure or pause changed. When AI checks are allowed again and the user is in a
    /// field, reload the model now and finish the sentences that were waiting.
    private func systemStateChanged() {
        if SystemGuard.isLowMemory || SystemGuard.isPaused { analyzer.cancelCheck() }
        else if !SystemGuard.isDictating, current != nil {
            if let model = ModelCatalog.shared.writingModel { OllamaClient.shared.warmUp(model: model) }
            analyzer.resume()
        }
        renderChrome()
    }

    /// The analyzer produced new issues: draw what we can now, and ask for fresh geometry.
    private func analysisChanged() {
        overlay.prune(to: analyzer.issues)
        tracker.setIssues(analyzer.issues)
        renderChrome()
    }

    /// Badge, card and assistant state (no AX calls here — this runs on the main thread).
    private func renderChrome() {
        guard let field = current else { badge.orderOut(nil); return }
        let trimmedEmpty = field.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Nothing typed yet → no badge (a tick on an empty box would claim a check that never ran).
        if let frame = overlay.fieldFrame, frame.height >= 18, !trimmedEmpty {
            badge.place(at: frame)
        } else {
            badge.orderOut(nil)
        }

        let errors = analyzer.issues.filter { $0.kind == .error }.count
        if !analyzer.issues.isEmpty {
            badge.badge.state = .issues(errors: errors, suggestions: analyzer.issues.count - errors)
        } else if analyzer.lastError != nil {
            badge.badge.state = .offline
        } else if analyzer.isChecking, SystemGuard.isLowMemory {
            badge.badge.state = .lowMemory
        } else if analyzer.isChecking {
            badge.badge.state = .checking
        } else {
            badge.badge.state = trimmedEmpty ? .idle : .clean
        }

        if card.isVisible, let id = cardIssueID, !overlay.placed.contains(where: { $0.issue.id == id }) {
            hideCard()
        }
        if assistant.isVisible { refreshAssistantModel() }
    }

    // MARK: Hover card

    private func mouseMoved() { hoverCheck(NSEvent.mouseLocation) }

    private func hoverCheck(_ cocoaPoint: CGPoint) {
        guard !assistant.isVisible else { return }
        if card.isVisible, card.frame.insetBy(dx: -4, dy: -4).contains(cocoaPoint) {
            cancelHide(); return
        }
        if let hit = overlay.issue(at: AX.toAX(cocoaPoint)) {
            cancelHide()
            if hit.issue.id == cardIssueID, card.isVisible { return }
            if pendingShow == nil { scheduleShow(hit, delay: card.isVisible ? 0.05 : 0.25) }
        } else {
            pendingShow?.cancel(); pendingShow = nil
            if card.isVisible, pendingHide == nil {
                let w = DispatchWorkItem { [weak self] in onMainThread { self?.hideCard() } }
                pendingHide = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
            }
        }
    }

    private func scheduleShow(_ hit: PlacedIssue, delay: TimeInterval) {
        let w = DispatchWorkItem { [weak self] in
            onMainThread {
                guard let self else { return }
                self.pendingShow = nil
                // Only show if the pointer is still on that underline.
                guard let now = self.overlay.issue(at: AX.toAX(NSEvent.mouseLocation)), now.issue.id == hit.issue.id else { return }
                self.showCard(now)
            }
        }
        pendingShow = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    private func cancelHide() { pendingHide?.cancel(); pendingHide = nil }

    func showCard(_ placed: PlacedIssue) {
        let issue = placed.issue
        cardIssueID = issue.id
        overlay.highlightedID = issue.id
        let anchor = placed.rects.first!
        let view = SuggestionCard(
            issue: issue,
            onAccept: { [weak self] in self?.accept(issue) },
            onDismiss: { [weak self] in self?.dismiss(issue) },
            onLearn: issue.source == .spelling ? { [weak self] in
                self?.analyzer.learn(issue.original)
                self?.hideCard()
            } : nil)
        card.show(view, below: anchor)
    }

    func hideCard() {
        pendingHide = nil
        cardIssueID = nil
        overlay.highlightedID = nil
        card.orderOut(nil)
    }

    func hidePanels() {
        hideCard()
        assistant.orderOut(nil)
        assistantModel.rewrite = .none
    }

    private func mouseDown() {
        let p = NSEvent.mouseLocation
        // Clicking an underline opens its card straight away.
        if let hit = overlay.issue(at: AX.toAX(p)) {
            pendingShow?.cancel(); pendingShow = nil
            if !assistant.isVisible { showCard(hit) }
            return
        }
        if card.isVisible, !card.frame.contains(p) { hideCard() }
        if assistant.isVisible, !assistant.frame.contains(p), !badge.frame.contains(p) {
            assistant.orderOut(nil)
            assistantModel.rewrite = .none
        }
    }

    // MARK: Actions

    func accept(_ issue: Issue) {
        guard let field = current, !issue.replacement.isEmpty else { return }
        let result = TextReplacer.replace(issue.range, expecting: issue.original, with: issue.replacement,
                             in: field.element, pid: field.pid)
        if result != .failed { analyzer.remove(issue, ignore: false) }
        hideCard()
        refreshSoon()
    }

    func dismiss(_ issue: Issue) {
        analyzer.remove(issue, ignore: true)
        hideCard()
    }

    /// Applies fixes from the end of the text backwards so earlier ranges stay valid.
    func acceptAll(_ kind: IssueKind?) {
        guard !busy, let field = current else { return }
        let targets = analyzer.issues
            .filter { (kind == nil || $0.kind == kind) && !$0.replacement.isEmpty }
            .sorted { $0.range.location > $1.range.location }
        busy = true
        Task { @MainActor in
            var lastStart = Int.max
            for issue in targets where issue.range.end <= lastStart {
                let r = TextReplacer.replace(issue.range, expecting: issue.original, with: issue.replacement,
                                             in: field.element, pid: field.pid)
                guard r != .failed else { continue }
                lastStart = issue.range.location
                analyzer.remove(issue, ignore: false)
                // Paste fallback needs the clipboard round-trip to finish before the next one.
                if r == .pasted { try? await Task.sleep(for: .milliseconds(700)) }
            }
            busy = false
            refreshSoon()
        }
    }

    private func refreshSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            onMainThread { self?.tracker.refreshNow() }
        }
    }

    // MARK: Assistant

    private func wireAssistant() {
        let m = assistantModel
        m.onAccept = { [weak self] in self?.accept($0) }
        m.onDismiss = { [weak self] in self?.dismiss($0) }
        m.onAcceptAll = { [weak self] in self?.acceptAll($0) }
        m.onClose = { [weak self] in self?.hidePanels() }
        m.onRewrite = { [weak self] style in self?.rewrite(style) }
        m.onApplyRewrite = { [weak self] text in self?.applyRewrite(text) }
    }

    private var rewriteTarget: (range: NSRange, original: String)?

    func toggleAssistant() {
        if assistant.isVisible { hidePanels(); return }
        hideCard()
        refreshAssistantModel()
        guard let frame = overlay.fieldFrame else { return }
        let badgeAX = CGRect(x: frame.maxX - 360, y: frame.maxY - 2, width: 1, height: 1)
        assistant.show(AssistantPanel(model: assistantModel), below: badgeAX)
    }

    private func refreshAssistantModel() {
        let m = assistantModel
        if m.issues != analyzer.issues { m.issues = analyzer.issues }
        if m.checking != analyzer.isChecking { m.checking = analyzer.isChecking }
        if m.status != analyzer.lastError { m.status = analyzer.lastError }
        let sel = current?.selection
        let hasSel = (sel?.length ?? 0) > 0
        if m.hasSelection != hasSel, case .none = m.rewrite { m.hasSelection = hasSel }
        resizeAssistant()
    }

    private func resizeAssistant() {
        guard assistant.isVisible, let host = assistant.contentView else { return }
        let size = host.fittingSize
        guard abs(size.height - assistant.frame.height) > 1 else { return }
        var f = assistant.frame
        f.origin.y += f.height - size.height  // keep the top edge fixed
        f.size = size
        assistant.setFrame(f, display: true)
    }

    func rewrite(_ style: OllamaClient.RewriteStyle) {
        guard let field = current else { return }
        let ns = field.text as NSString
        let target: NSRange
        if let sel = field.selection, sel.length > 0, sel.end <= ns.length { target = sel }
        else { target = NSRange(location: 0, length: ns.length) }
        let original = ns.substring(with: target)
        guard !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        assistantModel.hasSelection = target.length < ns.length
        guard let model = ModelCatalog.shared.writingModel else {
            assistantModel.rewrite = .failed(DictationController.noModelMessage + ".")
            resizeAssistantSoon()
            return
        }
        rewriteTarget = (target, original)
        assistantModel.rewrite = .working(style.rawValue)
        resizeAssistantSoon()
        Task { @MainActor in
            do {
                let out = try await OllamaClient.shared.rewrite(original, style: style, model: model)
                assistantModel.rewrite = .done(style.rawValue, out)
            } catch {
                assistantModel.rewrite = .failed("Rewrite failed — is Ollama running with \(model)?")
            }
            resizeAssistantSoon()
        }
    }

    func applyRewrite(_ text: String) {
        guard let field = current, let t = rewriteTarget else { return }
        TextReplacer.replace(t.range, expecting: t.original, with: text, in: field.element, pid: field.pid)
        rewriteTarget = nil
        hidePanels()
        refreshSoon()
    }

    private func resizeAssistantSoon() {
        DispatchQueue.main.async { [weak self] in onMainThread { self?.resizeAssistant() } }
    }
}

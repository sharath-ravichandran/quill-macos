import AppKit
import ApplicationServices

/// End-to-end self-test, run inside the installed (Accessibility-trusted) app:
///   open -W /Applications/Quill.app --args --selftest <dir-with-wavs>
/// Drives real apps (TextEdit, Safari, Brave) with real keystrokes and mouse events, then
/// checks what Quill did. Writes a report to ~/Library/Logs/Quill/ and quits.
/// Every synthetic keystroke is guarded: it is only sent while the expected app is frontmost.
@MainActor
final class SelfTest {
    private let quill: QuillController
    private let dictation = DictationController.shared
    private let audioDir: URL
    private var lines: [String] = []
    private var passed = 0, failed = 0
    private let src = CGEventSource(stateID: .hidSystemState)
    private let started = Date()
    private var originalMouse = CGPoint.zero

    private struct Aborted: Error { let reason: String }

    init(quill: QuillController, audioDir: URL) {
        self.quill = quill
        self.audioDir = audioDir
    }

    // MARK: Runner

    func run() async {
        originalMouse = AX.toAX(NSEvent.mouseLocation)
        log("Quill self-test — \(Date())")
        log("writing model: \(Settings.shared.model) · cleanup model: \(DictationStore.shared.data.cleanupModel.isEmpty ? "(same)" : DictationStore.shared.data.cleanupModel)")
        await section("Environment") { try await self.environment() }
        let textEditWasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty
        await section("Writing assistant · TextEdit") { try await self.writingAssistantTextEdit() }
        await section("Typing latency (freeze check)") { try await self.typingLatency() }
        await section("Dictation pipeline · TextEdit") { try await self.dictationTests() }
        await section("Dictation hotkeys (synthetic fn)") { try await self.hotkeyTests() }
        if !textEditWasRunning {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").forEach { $0.terminate() }
        }
        await section("Writing assistant · Safari") { try await self.browserTest(bundleID: "com.apple.Safari", appPath: "/Applications/Safari.app") }
        await section("Writing assistant · Brave (Chromium)") { try await self.browserTest(bundleID: "com.brave.Browser", appPath: "/Applications/Brave Browser.app") }
        // Chrome isn't the default browser here; available on demand with `--only chrome`.
        if only?.contains("chrome") == true {
            await section("Writing assistant · Chrome (cold start)") { try await self.browserTest(bundleID: "com.google.Chrome", appPath: "/Applications/Google Chrome.app") }
        }
        moveMouse(to: originalMouse, post: false)

        log("\nRESULT: \(passed) passed, \(failed) failed in \(Int(Date().timeIntervalSince(started)))s")
        writeReport()
        NSApp.terminate(nil)
    }

    /// `--only textedit,brave` runs a subset (keys: env, textedit, latency, dictation, hotkeys, safari, brave;
    /// add `hub` to open Quill Hub before the browser test).
    private lazy var only: Set<String>? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--only"), i + 1 < args.count else { return nil }
        return Set(args[i + 1].split(separator: ",").map(String.init))
    }()

    private func section(_ name: String, _ body: () async throws -> Void) async {
        let key = ["Environment": "env", "Writing assistant · TextEdit": "textedit", "Typing latency (freeze check)": "latency",
                   "Dictation pipeline · TextEdit": "dictation", "Dictation hotkeys (synthetic fn)": "hotkeys",
                   "Writing assistant · Safari": "safari", "Writing assistant · Brave (Chromium)": "brave",
                   "Writing assistant · Chrome (cold start)": "chrome"][name] ?? name
        if let only, !only.contains(key) { return }
        log("\n== \(name)")
        do { try await body() } catch let a as Aborted {
            fail("section aborted", a.reason)
        } catch {
            fail("section error", "\(error)")
        }
    }

    // MARK: Environment

    private func environment() async throws {
        check("Accessibility trusted", AX.isTrusted(prompt: false))
        check("Writing assistant enabled", Settings.shared.enabled)
        check("Dictation enabled", DictationStore.shared.data.enabled)
        let models = await OllamaClient.shared.listModels()
        check("Ollama reachable with \(Settings.shared.model)", models.contains(Settings.shared.model), "installed: \(models.joined(separator: ", "))")
        check("whisper.cpp + model installed", WhisperTranscriber.isAvailable(model: DictationStore.shared.data.whisperModel))
        check("Not paused / not low memory", !SystemGuard.isPaused && !SystemGuard.isLowMemory)
    }

    // MARK: Writing assistant (TextEdit)

    private var textEdit: AXUIElement?

    private func openTextEdit() async throws -> AXUIElement {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Quill Self-Test.txt")
        try "".write(to: url, atomically: true, encoding: .utf8)
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: cfg)
        guard await waitFor(8, { self.focusedTextArea(bundleID: "com.apple.TextEdit") != nil }) != nil,
              let el = focusedTextArea(bundleID: "com.apple.TextEdit") else {
            throw Aborted(reason: "TextEdit document didn't get focus")
        }
        textEdit = el
        return el
    }

    private func writingAssistantTextEdit() async throws {
        let el = try await openTextEdit()
        let attached = await waitFor(3) { self.quill.current?.bundleID == "com.apple.TextEdit" }
        check("Quill attaches to TextEdit's text view", attached != nil, attached.map { "after \(ms($0))" } ?? "")

        // 1. Real typing → underlines.
        let sentence = "Me and him goes to the store yesterday, and we buyed alot of apple. Their was a really very big sale."
        try type(sentence, into: "com.apple.TextEdit")
        let typedAt = Date()
        check("Typed text arrived in TextEdit", AX.string(el, kAXValueAttribute) == sentence)
        let spell = await waitFor(5) { self.quill.analyzer.issues.contains { $0.source == .spelling } }
        check("Instant spelling underline appears", spell != nil, spell.map { "after \(ms($0))" } ?? "")
        let model = await waitFor(40) { !self.quill.analyzer.isChecking && self.quill.analyzer.issues.contains { $0.source == .model } }
        check("Model issues arrive", model != nil, model != nil ? "\(ms(Date().timeIntervalSince(typedAt))) after last keystroke" : "timeout")
        let issues = quill.analyzer.issues
        let errors = issues.filter { $0.kind == .error }
        log("   issues: " + issues.map { "\($0.kind == .error ? "🔴" : "🔵") \($0.original)→\($0.replacement)" }.joined(separator: "  "))
        check("Finds ≥5 errors in the sample", errors.count >= 5, "\(errors.count) errors")
        for (bad, good) in [("buyed", "bought"), ("alot", "a lot"), ("Their", "There")] {
            check("Suggests \(bad) → \(good)", issues.contains { $0.original.contains(bad) && $0.replacement.contains(good) })
        }

        // 2. Geometry: every issue placed, inside the field, sensible line height.
        _ = await waitFor(2) { self.quill.overlay.placed.count == self.quill.analyzer.issues.count }
        let placed = quill.overlay.placed
        let frame = quill.overlay.fieldFrame ?? .zero
        check("Every issue has an underline on screen", placed.count == quill.analyzer.issues.count, "\(placed.count)/\(quill.analyzer.issues.count)")
        let sane = placed.allSatisfy { p in p.rects.allSatisfy { frame.insetBy(dx: -3, dy: -3).contains($0) && $0.height > 6 && $0.height < 60 } }
        check("Underline rects lie inside the text view", sane)
        if let p = placed.first(where: { $0.issue.original.contains("buyed") }), let r = p.rects.first,
           let charRect = AX.bounds(of: NSRange(location: p.issue.range.location, length: 1), in: el) {
            check("Underline for 'buyed' starts at that word", abs(r.minX - charRect.minX) < 2 && abs(r.midY - charRect.midY) < 4,
                  "rect \(Int(r.minX)),\(Int(r.minY)) vs char \(Int(charRect.minX)),\(Int(charRect.minY))")
        }
        check("Badge visible with a count", quill.badge.isVisible && {
            if case .issues = quill.badge.badge.state { return true } else { return false }
        }())

        // 3. Hover → card, move away → card hides.
        if let p = placed.first(where: { $0.issue.kind == .error }), let r = p.rects.first {
            try ensureFront("com.apple.TextEdit")
            moveMouse(to: CGPoint(x: r.midX, y: r.midY))
            let shown = await waitFor(2) { self.quill.card.isVisible }
            check("Hovering an underline opens the suggestion card", shown != nil, shown.map { "after \(ms($0))" } ?? "")
            check("Hovered issue is highlighted", quill.overlay.highlightedID == p.issue.id)
            let away = CGPoint(x: frame.midX, y: frame.maxY - 20)
            moveMouse(to: away)
            let hidden = await waitFor(3) { !self.quill.card.isVisible }
            check("Moving away hides the card", hidden != nil,
                  "card \(quill.card.frame) · pointer(cocoa) \(NSEvent.mouseLocation) · moved to(ax) \(away) · field(ax) \(frame) · hit=\(quill.overlay.issue(at: away)?.issue.original ?? "none")")
        }

        // 4. Accept one fix.
        if let buyed = quill.analyzer.issues.first(where: { $0.original.contains("buyed") }) {
            quill.accept(buyed)
            let done = await waitFor(3) { (AX.string(el, kAXValueAttribute) ?? "").contains("bought") }
            check("Accepting a fix edits TextEdit", done != nil, AX.string(el, kAXValueAttribute) ?? "")
            let others = await waitFor(4) { self.quill.analyzer.issues.contains { $0.original.contains("alot") } }
            check("Other underlines survive the edit", others != nil)
        }

        // 5. Dismiss stays dismissed across a re-check.
        if let victim = quill.analyzer.issues.first(where: { $0.kind == .suggestion }) ?? quill.analyzer.issues.last {
            quill.dismiss(victim)
            check("Dismiss removes the underline", !quill.analyzer.issues.contains { $0.original == victim.original && $0.replacement == victim.replacement })
            quill.recheck()
            _ = await waitFor(40) { !self.quill.analyzer.isChecking }
            check("Dismissed issue doesn't come back after re-check",
                  !quill.analyzer.issues.contains { $0.original == victim.original })
        }

        // 6. Accept all errors.
        quill.acceptAll(.error)
        _ = await waitFor(6) { !self.quill.analyzer.issues.contains { $0.kind == .error } }
        try await Task.sleep(for: .milliseconds(800))
        _ = await waitFor(40) { !self.quill.analyzer.isChecking }
        let afterAll = AX.string(el, kAXValueAttribute) ?? ""
        let remaining = quill.analyzer.issues.filter { $0.kind == .error }
        log("   after Accept all: \(afterAll)")
        check("Fix all errors leaves ≤1 error", remaining.count <= 1, remaining.map { "\($0.original)→\($0.replacement)" }.joined(separator: ", "))

        // 7. Rewrite via the assistant panel.
        quill.toggleAssistant()
        check("Badge opens the assistant panel", quill.assistant.isVisible)
        quill.rewrite(.formal)
        let rewritten = await waitFor(40) {
            if case .done = self.quill.assistantModel.rewrite { return true }
            if case .failed = self.quill.assistantModel.rewrite { return true }
            return false
        }
        if case let .done(_, text) = quill.assistantModel.rewrite {
            check("Formal rewrite produced", rewritten != nil, "\(ms(rewritten ?? 0)): \(text)")
            quill.applyRewrite(text)
            let applied = await waitFor(3) { AX.string(el, kAXValueAttribute) == text }
            check("Replace text applies the rewrite", applied != nil)
        } else {
            check("Formal rewrite produced", false, "\(quill.assistantModel.rewrite)")
        }
        check("Assistant panel closes after applying", !quill.assistant.isVisible)

        // 8. Clean text → no red underlines (false positives).
        try setText(el, "")
        try type("Thanks for the update. I'll review the proposal tomorrow and get back to you by Friday.", into: "com.apple.TextEdit")
        _ = await waitFor(3) { self.quill.analyzer.isChecking }
        _ = await waitFor(40) { !self.quill.analyzer.isChecking }
        let fp = quill.analyzer.issues.filter { $0.kind == .error }
        check("No red underlines on correct text", fp.isEmpty, fp.map { "\($0.original)→\($0.replacement)" }.joined(separator: ", "))
    }

    // MARK: Typing latency

    /// Keystroke → character visible through AX, with Quill paused vs active (while a model check runs).
    private func typingLatency() async throws {
        guard let el = textEdit else { throw Aborted(reason: "no TextEdit document") }
        try setText(el, "")
        SystemGuard.togglePause()
        try await Task.sleep(for: .milliseconds(600))
        let paused = try await measureKeystrokes(el, "the quick brown fox jumps over the lazy dog ")
        SystemGuard.togglePause()
        try await Task.sleep(for: .milliseconds(600))
        try type("Me and him goes to the store. ", into: "com.apple.TextEdit")
        _ = await waitFor(3) { self.quill.analyzer.isChecking }
        let active = try await measureKeystrokes(el, "we buyed alot of apple and their was a sale ")
        let mp = median(paused), ma = median(active), pp = p95(paused), pa = p95(active)
        log(String(format: "   keystroke→visible: paused median %.0fms p95 %.0fms · active median %.0fms p95 %.0fms", mp, pp, ma, pa))
        check("Typing stays responsive with Quill active (p95 < 100ms, < paused + 50ms)", pa < 100 && pa < pp + 50)
        _ = await waitFor(40) { !self.quill.analyzer.isChecking }
    }

    private func measureKeystrokes(_ el: AXUIElement, _ text: String) async throws -> [Double] {
        var out: [Double] = []
        for c in text {
            try ensureFront("com.apple.TextEdit")
            let before = (AX.string(el, kAXValueAttribute) ?? "").count
            let t0 = Date()
            typeChar(c)
            while (AX.string(el, kAXValueAttribute) ?? "").count == before, Date().timeIntervalSince(t0) < 1 {
                try await Task.sleep(for: .milliseconds(2))
            }
            out.append(Date().timeIntervalSince(t0) * 1000)
            try await Task.sleep(for: .milliseconds(40))
        }
        return out
    }

    // MARK: Dictation

    private func dictationTests() async throws {
        guard let el = textEdit else { throw Aborted(reason: "no TextEdit document") }
        try setText(el, "")
        _ = await waitFor(1) { false }

        // D1: fillers + backtrack.
        try await dictate("backtrack.wav", el: el) { out in
            self.check("Dictation inserts cleaned text", out.contains("Tuesday") && out.contains("3") && !out.lowercased().contains("um ") && !out.contains("at 2"), out)
        }
        // D2: continuing after existing text adds a space.
        try placeCaretAtEnd(el)
        let before = AX.string(el, kAXValueAttribute) ?? ""
        try await dictate("continue.wav", el: el) { out in
            let added = String(out.dropFirst(before.count))
            self.check("Continuation is separated by a space", added.hasPrefix(" ") || added.hasPrefix("\n"), added)
        }
        // D3: spoken list → numbered list.
        try setText(el, "")
        try await dictate("list.wav", el: el) { out in
            self.check("Spoken list becomes a numbered list", out.contains("1.") && out.contains("2.") && out.contains("3."), out)
        }
        // D4: dictated question isn't answered.
        try setText(el, "")
        try await dictate("question.wav", el: el) { out in
            self.check("Dictated question is typed, not answered", out.contains("?") && !out.contains("Paris"), out)
        }
        // D5: snippet expansion.
        let saved = DictationStore.shared.data.snippets
        DictationStore.shared.data.snippets.append(Snippet(trigger: "my calendar link", expansion: "https://cal.com/quill-test"))
        try setText(el, "")
        try await dictate("snippet.wav", el: el) { out in
            self.check("Snippet trigger expands", out.contains("https://cal.com/quill-test"), out)
        }
        DictationStore.shared.data.snippets = saved
        // D6: Command Mode on a selection.
        try setText(el, "hey, so basically we cant make it to the meeting tmrw because of some stuff that came up.")
        _ = AX.setRange(el, kAXSelectedTextRangeAttribute, NSRange(location: 0, length: (AX.string(el, kAXValueAttribute)! as NSString).length))
        let original = AX.string(el, kAXValueAttribute) ?? ""
        try await dictate("command.wav", el: el, command: true) { out in
            self.check("Command Mode rewrites the selection", out != original && !out.lowercased().contains("make this") && out.count > 20, out)
        }
        // D7: ⌥1 Polish transform via the real global shortcut.
        try setText(el, "so the thing is that we really need to like finish the report because the client is waiting and also it is late.")
        let pre = AX.string(el, kAXValueAttribute) ?? ""
        try ensureFront("com.apple.TextEdit")
        postKey(18, flags: .maskAlternate)  // ⌥1
        let polished = await waitFor(40) { (AX.string(el, kAXValueAttribute) ?? pre) != pre }
        check("⌥1 Polish rewrites the field", polished != nil, (AX.string(el, kAXValueAttribute) ?? "") + (polished.map { " (\(ms($0)))" } ?? ""))
    }

    private func dictate(_ file: String, el: AXUIElement, command: Bool = false, verify: (String) -> Void) async throws {
        let url = audioDir.appendingPathComponent(file)
        guard let wav = try? Data(contentsOf: url), wav.count > 44 else { throw Aborted(reason: "missing \(file)") }
        let samples = wav.dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }.map { Float($0) / 32768 }
        try ensureFront("com.apple.TextEdit")
        let before = AX.string(el, kAXValueAttribute) ?? ""
        let t0 = Date()
        await dictation.simulateDictation(samples, command: command)
        _ = await waitFor(3) { (AX.string(el, kAXValueAttribute) ?? "") != before }
        let out = AX.string(el, kAXValueAttribute) ?? ""
        log("   [\(file)] heard: \"\(dictation.lastTranscript)\" · \(ms(Date().timeIntervalSince(t0))) end-to-end")
        verify(out)
        try await Task.sleep(for: .milliseconds(900))  // let the clipboard restore finish
    }

    // MARK: Hotkeys

    private func hotkeyTests() async throws {
        try ensureFront("com.apple.TextEdit")
        // Hold fn ~1.2 s → recording; release → back to idle (room audio: may be "no speech").
        postFn(down: true)
        let rec = await waitFor(2) { self.dictation.isRecording }
        check("Holding fn starts recording", rec != nil, rec.map { "after \(ms($0))" } ?? "never started")
        try await Task.sleep(for: .milliseconds(1200))
        postFn(down: false)
        let idle = await waitFor(20) { self.dictation.isIdle }
        check("Releasing fn finishes and returns to idle", idle != nil)

        // Single short tap → discarded.
        try await Task.sleep(for: .milliseconds(700))
        postFn(down: true); try await Task.sleep(for: .milliseconds(120)); postFn(down: false)
        try await Task.sleep(for: .milliseconds(900))
        check("A single short tap is discarded", dictation.isIdle)

        // Double-tap → hands-free; Esc cancels.
        postFn(down: true); try await Task.sleep(for: .milliseconds(100)); postFn(down: false)
        try await Task.sleep(for: .milliseconds(150))
        postFn(down: true); try await Task.sleep(for: .milliseconds(100)); postFn(down: false)
        try await Task.sleep(for: .milliseconds(1000))
        check("Double-tap keeps recording hands-free", dictation.isRecording)
        try ensureFront("com.apple.TextEdit")
        postKey(53)  // Esc
        let cancelled = await waitFor(2) { self.dictation.isIdle }
        check("Esc cancels hands-free dictation", cancelled != nil)
    }

    // MARK: Browsers

    private func browserTest(bundleID: String, appPath: String) async throws {
        guard FileManager.default.fileExists(atPath: appPath) else { log("   (not installed — skipped)"); return }
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
        let html = """
        <!doctype html><title>Quill Self-Test</title>
        <style>html,body{margin:0;height:100%}textarea{box-sizing:border-box;width:100%;height:100%;font:18px -apple-system;padding:24px}</style>
        <textarea autofocus></textarea>
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("quill-selftest.html")
        try html.write(to: url, atomically: true, encoding: .utf8)
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: appPath), configuration: cfg)
        guard await waitFor(10, { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID && self.windowTitle(bundleID)?.contains("Quill Self-Test") == true }) != nil else {
            throw Aborted(reason: "test page didn't come to the front")
        }
        try await Task.sleep(for: .milliseconds(800))
        // Always click into the textarea (centre of the window): AX may report a stale focused
        // element from another tab while keystrokes would go to the address bar.
        if let wf = frontWindowFrame(bundleID) {
            try ensureFront(bundleID)
            click(at: CGPoint(x: wf.midX, y: wf.midY + 40))
            try await Task.sleep(for: .milliseconds(400))
        }
        // A cold Chromium builds its web accessibility tree lazily after it's switched on: give it
        // time, clicking into the page again every few seconds.
        let t0 = Date()
        var attached: Double?
        for _ in 0..<3 {
            attached = await waitFor(4) { self.quill.current?.bundleID == bundleID }
            if attached != nil { break }
            if let wf = frontWindowFrame(bundleID) { try ensureFront(bundleID); click(at: CGPoint(x: wf.midX, y: wf.midY + 40)) }
        }
        attached = attached.map { _ in Date().timeIntervalSince(t0) }
        log("   focused before typing: \(describeFocus(bundleID))")
        check("Quill detects the web textarea", attached != nil, attached.map { "after \(ms($0))" } ?? "no editable element found via Accessibility")
        if attached != nil, only?.contains("hub") == true {
            // Real use: the user opened Quill Hub (Quill becomes active), then went back to the browser.
            HubWindowController.shared.show()
            try await Task.sleep(for: .milliseconds(800))
            NSApp.windows.first { $0.title == "Quill" }?.close()
            if let wf = frontWindowFrame(bundleID) {
                NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.activate()
                try await Task.sleep(for: .milliseconds(500))
                click(at: CGPoint(x: wf.midX, y: wf.midY + 40))
                try await Task.sleep(for: .milliseconds(500))
            }
            log("   after opening Hub and returning: front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?")")
        }
        if attached != nil {
            try type("Their going to the meeting tomorow, and they has the slides.", into: bundleID)
            log("   focused after typing: \(describeFocus(bundleID))")
            log("   Quill sees: \(String((quill.current?.text ?? "nil").prefix(80)).debugDescription)")
            check("Typed text reached the page", (focusedTextArea(bundleID: bundleID).flatMap { AX.string($0, kAXValueAttribute) } ?? "").contains("meeting"))
            let got = await waitFor(40) { !self.quill.analyzer.isChecking && self.quill.analyzer.issues.contains { $0.source == .model } }
            log("   issues: " + quill.analyzer.issues.map { "\($0.original)→\($0.replacement)" }.joined(separator: "  "))
            check("Issues found in the browser", got != nil && !quill.analyzer.issues.isEmpty)
            _ = await waitFor(3) { !self.quill.overlay.placed.isEmpty }
            check("Underlines positioned in the browser", !quill.overlay.placed.isEmpty, "\(quill.overlay.placed.count) of \(quill.analyzer.issues.count) placed")
            _ = await waitFor(3) { self.quill.badge.isVisible }
            let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(quill.badge.windowNumber)) as? [[String: Any]])?.first
            log("   window server: badge onscreen=\(info?[kCGWindowIsOnscreen as String] ?? "nil") bounds=\(info?[kCGWindowBounds as String] ?? "nil") · overlay visible=\(quill.overlay.fieldFrame != nil)")
            check("Badge visible in the browser", quill.badge.isVisible,
                  "state \(quill.badge.badge.state) · badge \(quill.badge.frame) · field(ax) \(String(describing: quill.overlay.fieldFrame)) · text \(quill.current?.text.count ?? -1) chars")
            quill.toggleAssistant()
            check("Badge opens the assistant panel in the browser", quill.assistant.isVisible)
            quill.hidePanels()
            if let issue = quill.analyzer.issues.first(where: { $0.original.lowercased().contains("tomorow") }), let field = quill.current {
                quill.accept(issue)
                let ok = await waitFor(3) { (AX.string(field.element, kAXValueAttribute) ?? "").contains("tomorrow") }
                check("Accepting a fix works in the browser", ok != nil)
            }
        }
        // Close only our tab/window.
        if windowTitle(bundleID)?.contains("Quill Self-Test") == true, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID {
            postKey(13, flags: .maskCommand)  // ⌘W
            try await Task.sleep(for: .milliseconds(500))
            // A "leave page?" sheet would need Return; the textarea has no beforeunload, so none expected.
        }
        if !wasRunning { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).forEach { $0.terminate() } }
    }

    // MARK: AX helpers

    private func focusedTextArea(bundleID: String) -> AXUIElement? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return nil }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        guard let el = AX.element(appEl, kAXFocusedUIElementAttribute), FocusTracker.isEditableText(el) else { return nil }
        return el
    }

    private func describeFocus(_ bundleID: String) -> String {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return "no app" }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        guard let el = AX.element(appEl, kAXFocusedUIElementAttribute) else {
            let eui = AX.value(appEl, "AXEnhancedUserInterface").map { "\($0)" } ?? "unset"
            let manual = AX.value(appEl, "AXManualAccessibility").map { "\($0)" } ?? "unset"
            var tree = ""
            func walk(_ e: AXUIElement, _ depth: Int) {
                guard depth < 7, tree.count < 1500 else { return }
                let role = AX.string(e, kAXRoleAttribute) ?? "?"
                let focused = AX.bool(e, kAXFocusedAttribute) == true ? "*" : ""
                tree += "\n      " + String(repeating: "  ", count: depth) + role + focused
                guard let kids = AX.value(e, kAXChildrenAttribute) as? [AXUIElement] else { return }
                for k in kids.prefix(6) { walk(k, depth + 1) }
            }
            if let w = AX.element(appEl, kAXFocusedWindowAttribute) { walk(w, 0) } else { tree = " (no focused window)" }
            return "no focused element · AXEnhancedUserInterface=\(eui) AXManualAccessibility=\(manual) · tree:\(tree)"
        }
        let parts = [kAXRoleAttribute, kAXSubroleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute].map { AX.string(el, $0) ?? "-" }
        let value = String((AX.string(el, kAXValueAttribute) ?? "nil").prefix(50))
        return "role=\(parts[0]) sub=\(parts[1]) desc=\(parts[2]) id=\(parts[3]) editable=\(FocusTracker.isEditableText(el)) value=\(value.debugDescription)"
    }

    private func windowTitle(_ bundleID: String) -> String? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return nil }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        return AX.element(appEl, kAXFocusedWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) }
    }

    private func frontWindowFrame(_ bundleID: String) -> CGRect? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return nil }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        return AX.element(appEl, kAXFocusedWindowAttribute).flatMap { AX.frame($0) }
    }

    private func setText(_ el: AXUIElement, _ s: String) throws {
        guard AX.set(el, kAXValueAttribute, s as CFString) else { throw Aborted(reason: "couldn't set text") }
    }

    private func placeCaretAtEnd(_ el: AXUIElement) throws {
        let n = ((AX.string(el, kAXValueAttribute) ?? "") as NSString).length
        _ = AX.setRange(el, kAXSelectedTextRangeAttribute, NSRange(location: n, length: 0))
    }

    // MARK: Event helpers

    private func ensureFront(_ bundleID: String) throws {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID else {
            throw Aborted(reason: "\(bundleID) is no longer frontmost (did someone switch apps?) — stopped sending input")
        }
    }

    private func type(_ text: String, into bundleID: String) throws {
        for c in text {
            try ensureFront(bundleID)
            typeChar(c)
            usleep(12_000)
        }
        usleep(150_000)
    }

    private func typeChar(_ c: Character) {
        let units = Array(String(c).utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)
            e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            e?.post(tap: .cghidEventTap)
        }
    }

    private func postKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }

    private func postFn(down: Bool) {
        let e = CGEvent(keyboardEventSource: src, virtualKey: 63, keyDown: down)
        e?.type = .flagsChanged
        e?.flags = down ? .maskSecondaryFn : []
        e?.post(tap: .cghidEventTap)
    }

    private func moveMouse(to p: CGPoint, post: Bool = true) {
        CGWarpMouseCursorPosition(p)
        if post { CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap) }
    }

    private func click(at p: CGPoint) {
        for t in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
    }

    // MARK: Reporting

    /// Polls `cond` every 50 ms; returns seconds taken, or nil on timeout.
    private func waitFor(_ timeout: Double, _ cond: () -> Bool) async -> Double? {
        let t0 = Date()
        while Date().timeIntervalSince(t0) < timeout {
            if cond() { return Date().timeIntervalSince(t0) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return cond() ? timeout : nil
    }

    private func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if ok { passed += 1 } else { failed += 1 }
        log("\(ok ? "  ✅" : "  ❌") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    }

    private func fail(_ name: String, _ detail: String) { check(name, false, detail) }

    private func log(_ s: String) {
        lines.append(s)
        Log.system.notice("selftest: \(s, privacy: .public)")
    }

    private func ms(_ s: Double) -> String { "\(Int(s * 1000))ms" }
    private func median(_ xs: [Double]) -> Double { xs.isEmpty ? 0 : xs.sorted()[xs.count / 2] }
    private func p95(_ xs: [Double]) -> Double { xs.isEmpty ? 0 : xs.sorted()[min(xs.count - 1, Int(Double(xs.count) * 0.95))] }

    private func writeReport() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Quill")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("selftest-latest.txt")
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

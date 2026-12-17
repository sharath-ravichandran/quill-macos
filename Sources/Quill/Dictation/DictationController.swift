import AppKit
import ApplicationServices

/// Voice dictation, Wispr Flow-style: hold a key, speak, release → cleaned-up text is pasted
/// into whatever app has focus. Also Command Mode (spoken edits) and ⌥-number Transforms.
@MainActor
final class DictationController {
    static let shared = DictationController()

    private let recorder = AudioRecorder()
    private let hotkeys = HotkeyMonitor()
    let bar = FlowBar()
    private var store: DictationStore { .shared }

    private enum State { case idle, recording, processing }
    private var state = State.idle
    private var command = false
    private var handsFree = false
    /// The mic is delivering real sound (see `AudioRecorder.onLive`); until then the bar says
    /// "Starting microphone…" so the user doesn't start talking into silence.
    private var live = false
    /// Key is down but the mic isn't running yet (permission check / engine start).
    private var pendingBegin = false
    private var startedAt = Date()
    private var tick: Timer?
    private var target: Target?
    private static let maxDuration: TimeInterval = 20 * 60

    /// Snapshot of where the user was when they started talking.
    private struct Target {
        let app: NSRunningApplication?
        let element: AXUIElement?
        let text: String?
        let selection: NSRange?
        let context: DictationContext
        var selectedText: String? {
            guard let text, let sel = selection, sel.length > 0, sel.end <= (text as NSString).length else { return nil }
            return (text as NSString).substring(with: sel)
        }
    }

    func start() {
        hotkeys.key = store.data.key
        hotkeys.onEvent = { [weak self] e in self?.handle(e) }
        hotkeys.start()
        recorder.onLevel = { [weak self] l in self?.bar.model.push(level: l) }
        recorder.onLive = { [weak self] in self?.micIsLive() }
        bar.model.onStop = { [weak self] in self?.hotkeys.reset(); self?.finish() }
        bar.model.onCancel = { [weak self] in self?.hotkeys.reset(); self?.cancel() }
        TransformHotkeys.shared.onTrigger = { [weak self] slot in self?.runTransform(slot: slot) }
        applySettings()
    }

    /// Re-read settings that need side effects (hotkeys, whisper server).
    func applySettings() {
        hotkeys.key = store.data.key
        TransformHotkeys.shared.register(slots: store.data.enabled ? store.data.transforms.map(\.slot) : [])
        if WhisperTranscriber.shared.isRunning { ensureWhisper() }  // pick up model/engine changes
    }

    /// Whisper (~1.5 GB) is started on the first dictation, not at launch, and stopped again
    /// after 10 idle minutes or under memory pressure.
    func ensureWhisper() {
        guard store.data.enabled, store.data.engine == .whisper, !SystemGuard.isLowMemory, !SystemGuard.isPaused else {
            WhisperTranscriber.shared.stop(); return
        }
        WhisperTranscriber.shared.ensureRunning(model: store.data.whisperModel)
        whisperIdle?.cancel()
        let w = DispatchWorkItem { WhisperTranscriber.shared.stop() }
        whisperIdle = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 600, execute: w)
    }
    private var whisperIdle: DispatchWorkItem?

    func shutdown() { WhisperTranscriber.shared.stop() }

    static let noModelMessage = "No AI model selected — choose one in Quill Hub → Settings"

    // MARK: Hotkey events

    private func handle(_ e: HotkeyMonitor.Event) {
        switch e {
        case .begin: begin()
        case .finish: finish()
        case .cancel: cancel()
        case .becomeHandsFree:
            handsFree = true
            if state == .recording, live { bar.set(.listening(command: command, handsFree: true)) }
        case .becomeCommand:
            if state == .recording, !command {
                command = true
                if live { bar.set(.listening(command: true, handsFree: handsFree)) }
            }
        }
    }

    private func begin() {
        guard state == .idle else { return }
        Log.dictation.info("begin")
        pendingBegin = true
        ensureWhisper()  // loads while the user speaks
        // Show the bar on key-down; starting the mic can take a moment.
        bar.set(.working("Starting microphone…"))
        Task {
            guard await AudioRecorder.requestPermission() else {
                pendingBegin = false
                bar.set(.message("Microphone access needed: System Settings → Privacy → Microphone"))
                hotkeys.reset()
                return
            }
            guard state == .idle, pendingBegin else { if state == .idle { bar.set(.hidden) }; return }
            recorder.preferBuiltInOverBluetooth = store.data.microphone == .automatic
            live = false
            handsFree = false
            do {
                try await recorder.start()
            } catch {
                pendingBegin = false
                bar.set(.message(error.localizedDescription))
                hotkeys.reset()
                return
            }
            // Released or cancelled while the mic was starting.
            guard state == .idle, pendingBegin else {
                recorder.stop()
                if state == .idle { bar.set(.hidden) }
                return
            }
            pendingBegin = false
            target = captureTarget()
            state = .recording
            SystemGuard.isDictating = true
            if !SystemGuard.isLowMemory, store.data.cleanup != .none,
               let model = ModelCatalog.shared.cleanupModel {
                OllamaClient.shared.warmUp(model: model)
            }
            command = false
            startedAt = Date()
            // Normally the mic goes live within ~0.2 s; don't wait forever on a silent input.
            let started = startedAt
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                onMainThread { if self?.startedAt == started { self?.micIsLive() } }
            }
            tick?.invalidate()
            tick = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                onMainThread {
                    guard let self, self.state == .recording else { return }
                    self.bar.model.elapsed = Date().timeIntervalSince(self.startedAt)
                    if self.bar.model.elapsed > Self.maxDuration { self.hotkeys.reset(); self.finish() }
                }
            }
        }
    }

    private func micIsLive() {
        guard state == .recording, !live else { return }
        live = true
        if store.data.playSounds { NSSound(named: "Tink")?.play() }
        bar.set(.listening(command: command, handsFree: handsFree))
    }

    private func cancel() {
        Log.dictation.info("cancel (state=\(String(describing: self.state), privacy: .public))")
        SystemGuard.isDictating = false
        pendingBegin = false
        tick?.invalidate()
        if state == .recording { recorder.stop() }
        state = .idle
        bar.set(.hidden)
    }

    private func finish() {
        guard state == .recording else {
            // Released before the mic came up: nothing to do.
            Log.dictation.info("finish before recording started")
            pendingBegin = false
            if state == .idle { bar.set(.hidden) }
            return
        }
        tick?.invalidate()
        let samples = recorder.stop()
        let peak = recorder.peak
        let seconds = Double(samples.count) / AudioRecorder.sampleRate
        state = .processing
        if store.data.playSounds { NSSound(named: "Pop")?.play() }

        let isCommand = command
        let target = self.target
        Task { await process(samples, peak: peak, isCommand: isCommand, target: target) }
    }

    /// Everything after the microphone: transcribe → (Command Mode | cleanup) → paste.
    private func process(_ samples: [Float], peak: Float, isCommand: Bool, target: Target?) async {
        defer { state = .idle; SystemGuard.isDictating = false }
        let seconds = Double(samples.count) / AudioRecorder.sampleRate
        Log.dictation.info("finish: \(String(format: "%.2f", seconds))s audio, peak \(String(format: "%.4f", peak))")
        guard seconds > 0.4, peak > 0.006 else {
            Log.dictation.notice("no speech: too short or too quiet")
            bar.set(.message("No speech detected"))
            return
        }
        let loading = store.data.engine == .whisper && WhisperTranscriber.isAvailable(model: store.data.whisperModel)
            && !WhisperTranscriber.shared.isReady
        bar.set(.working(loading ? "Loading speech model…" : "Transcribing…"))
        let raw: String
        do {
            raw = try await transcribe(samples)
        } catch {
            Log.dictation.error("transcription failed: \(error.localizedDescription, privacy: .public)")
            bar.set(.message("Transcription failed: \(error.localizedDescription)"))
            return
        }
        Log.dictation.info("transcript: \(raw.count) chars")
        lastTranscript = raw
        guard !raw.isEmpty, !Self.isHallucination(raw) else {
            Log.dictation.notice("no speech: empty or hallucinated transcript")
            bar.set(.message("No speech detected"))
            return
        }
        if isCommand {
            await runCommand(raw, target: target, seconds: seconds)
        } else {
            await deliverDictation(raw, target: target, seconds: seconds)
        }
    }

    // MARK: Test hooks (used by --selftest)

    /// The last raw transcript, for the self-test report.
    private(set) var lastTranscript = ""
    var isIdle: Bool { state == .idle && !pendingBegin }
    var isRecording: Bool { state == .recording }

    /// Runs recorded audio through the exact pipeline a real dictation uses, into the focused app.
    func simulateDictation(_ samples: [Float], command: Bool) async {
        guard state == .idle else { return }
        ensureWhisper()
        state = .processing
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) } * 0.3
        await process(samples, peak: peak, isCommand: command, target: captureTarget())
    }

    private func transcribe(_ samples: [Float]) async throws -> String {
        let d = store.data
        let vocab = d.dictionary + d.replacements.map(\.to)
        if d.engine == .whisper, WhisperTranscriber.isAvailable(model: d.whisperModel) {
            do { return try await WhisperTranscriber.shared.transcribe(samples, language: d.language, vocabulary: vocab) }
            catch { /* fall through to Apple */ }
        }
        return try await AppleTranscriber.shared.transcribe(samples, language: d.language, vocabulary: vocab)
    }

    /// Whisper's well-known outputs for silence / noise.
    nonisolated static func isHallucination(_ s: String) -> Bool {
        let t = s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return ["thank you", "thanks for watching", "you", "bye", "thank you for watching", "[blank_audio]",
                "blank_audio", "music", "silence"].contains(t) || t.isEmpty
    }

    // MARK: Dictation

    private func deliverDictation(_ raw: String, target: Target?, seconds: Double) async {
        let data = store.data
        let context = target?.context ?? DictationContext(appName: "an app", category: .other, textBefore: "")
        var text = raw
        // The cleanup model (by default the writing model, so only one model is ever resident in
        // GPU-wired memory). With none selected, only the model-free steps run.
        let model = ModelCatalog.shared.cleanupModel
        if (data.cleanup != .none && model != nil) || !data.snippets.isEmpty || !data.replacements.isEmpty {
            if model != nil, data.cleanup != .none { bar.set(.working("Refining…")) }
            text = await Refiner.refine(raw, context: context, data: data, model: model,
                                        fallbackModel: ModelCatalog.shared.writingModel)
        }
        text = Self.fitToCursor(text, before: context.textBefore)
        guard !text.isEmpty else { bar.set(.hidden); return }
        insert(text, into: target)
        store.addHistory(HistoryEntry(app: context.appName, raw: raw, cleaned: text, seconds: seconds))
    }

    /// Adds a separating space when continuing after a word.
    nonisolated static func fitToCursor(_ text: String, before: String) -> String {
        var t = text.trimmingCharacters(in: .whitespaces)
        guard let last = before.last, let first = t.first else { return t }
        if !last.isWhitespace, !"([{\"'“‘/".contains(last), !",.;:!?)]}".contains(first) { t = " " + t }
        return t
    }

    private func insert(_ text: String, into target: Target?) {
        guard let app = target?.app, app.isActive, !app.isTerminated else {
            copyOnly(text)
            return
        }
        // Take the baseline immediately before paste. The editor may have
        // replaced its input node during recording or model inference.
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)
        let focused = AX.element(application, kAXFocusedUIElementAttribute)
        let field = focused.flatMap { PasteField($0) }
        if let original = target?.element, let focused, !CFEqual(original, focused),
           PasteField.isTextInput(original), PasteField.isTextInput(focused) {
            copyOnly(text)
            return
        }
        if let focused, AX.string(focused, kAXSubroleAttribute) == "AXSecureTextField"
            || AX.string(focused, kAXRoleAttribute) == "AXSecureTextField" {
            copyOnly(text)
            return
        }
        bar.set(.hidden)
        Paster.paste(text, pid: app.processIdentifier, field: field) { [weak self] in
            guard let self, self.state == .idle, !self.pendingBegin else { return }
            self.bar.set(.message("Copied to clipboard · ⌘V to paste"))
        }
    }

    private func copyOnly(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        bar.set(.message("Copied to clipboard"))
    }

    // MARK: Command Mode

    private func runCommand(_ instruction: String, target: Target?, seconds: Double) async {
        let context = target?.context ?? DictationContext(appName: "an app", category: .other, textBefore: "")
        if let q = Refiner.searchQuery(in: instruction), target?.selectedText == nil {
            let query = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? q
            if let url = URL(string: "https://www.perplexity.ai/search?q=\(query)") { NSWorkspace.shared.open(url) }
            bar.set(.hidden)
            return
        }
        let selected = target?.selectedText
        let fieldText = target?.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? target?.text : nil
        let source = selected ?? fieldText
        guard let model = ModelCatalog.shared.writingModel else { bar.set(.message(Self.noModelMessage)); return }
        bar.set(.working(source == nil ? "Writing…" : "Editing…"))
        let output: String
        do {
            output = try await Refiner.command(instruction, on: source, context: context, model: model)
        } catch {
            bar.set(.message("Ollama isn't responding"))
            return
        }
        store.addHistory(HistoryEntry(app: context.appName, raw: instruction, cleaned: output, seconds: seconds, command: true))
        guard let target, let el = target.element else { bar.set(.result(output)); return }
        if selected == nil, fieldText != nil, let text = target.text {
            // Edit the whole field: select it all first.
            _ = AX.setRange(el, kAXSelectedTextRangeAttribute, NSRange(location: 0, length: (text as NSString).length))
        }
        Paster.paste(output)
        bar.set(.hidden)
    }

    // MARK: Transforms (⌥1…⌥9)

    private func runTransform(slot: Int) {
        if slot == TransformHotkeys.pauseID {
            if SystemGuard.isPaused { SystemGuard.togglePause(); bar.set(.message("Quill resumed")) }
            else { cancel(); SystemGuard.togglePause(); bar.set(.message("Quill paused · ⌃⌥⌘P to resume")) }
            return
        }
        guard !SystemGuard.isPaused, state == .idle, let t = store.data.transforms.first(where: { $0.slot == slot }) else { return }
        guard let model = ModelCatalog.shared.writingModel else { bar.set(.message(Self.noModelMessage)); return }
        guard let target = captureTarget(), let el = target.element else {
            bar.set(.message("Select some text first")); return
        }
        let source: String
        if let sel = target.selectedText { source = sel }
        else if let text = target.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            source = text
            _ = AX.setRange(el, kAXSelectedTextRangeAttribute, NSRange(location: 0, length: (text as NSString).length))
        } else if let last = store.data.history.first, Date().timeIntervalSince(last.date) < 60 {
            source = last.cleaned
        } else {
            bar.set(.message("Select some text first")); return
        }
        state = .processing
        bar.set(.working("\(t.name)…"))
        Task {
            defer { state = .idle }
            do {
                let out = try await Refiner.transform(source, with: t, model: model)
                Paster.paste(out)
                bar.set(.hidden)
            } catch {
                bar.set(.message("\(t.name) failed — is Ollama running?"))
            }
        }
    }

    // MARK: Context

    private func captureTarget() -> Target? {
        let app = NSWorkspace.shared.frontmostApplication
        guard let app, app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.3)
        let window = AX.element(appEl, kAXFocusedWindowAttribute)
        let title = window.flatMap { AX.string($0, kAXTitleAttribute) }
        let category = AppContextDetector.category(bundleID: app.bundleIdentifier, windowTitle: title)

        var el = AX.element(appEl, kAXFocusedUIElementAttribute)
        var text: String?
        var selection: NSRange?
        if let e = el, PasteField.isTextInput(e), let v = AX.string(e, kAXValueAttribute) {
            text = v
            selection = AX.range(e, kAXSelectedTextRangeAttribute)
        } else if let e = el, !AX.isSettable(e, kAXValueAttribute), AX.string(e, kAXSelectedTextAttribute) == nil {
            el = nil  // focus is on something that isn't text
        }
        var before = ""
        if let text, let sel = selection {
            let ns = text as NSString
            let end = min(sel.location, ns.length)
            let start = max(0, end - 300)
            before = ns.substring(with: NSRange(location: start, length: end - start))
        }
        let name = app.localizedName ?? "an app"
        return Target(app: app, element: el, text: text, selection: selection,
                      context: DictationContext(appName: name, category: category, textBefore: before))
    }
}

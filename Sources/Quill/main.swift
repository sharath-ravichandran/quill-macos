import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let controller = QuillController()
    private var started = false
    private var lastExternalApp: NSRunningApplication?
    private let writingModelMenu = NSMenu()
    private let cleanupModelMenu = NSMenu()

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = NSImage(named: "MenuIcon") ?? NSImage(systemSymbolName: "text.badge.checkmark", accessibilityDescription: "Quill")
        icon?.isTemplate = true  // tinted by macOS for light/dark menu bars
        icon?.size = NSSize(width: 18, height: 18)
        statusItem.button?.image = icon
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        writingModelMenu.delegate = self
        cleanupModelMenu.delegate = self

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            onMainThread {
                if let app, app.bundleIdentifier != Bundle.main.bundleIdentifier { self?.lastExternalApp = app }
            }
        }
        lastExternalApp = NSWorkspace.shared.frontmostApplication

        Task { await self.prepareModel() }
        enableLaunchAtLoginOnFirstInstall()
        waitForAccessibility(prompt: true)
    }

    private func waitForAccessibility(prompt: Bool) {
        if AX.isTrusted(prompt: prompt) {
            guard !started else { return }
            Log.system.notice("accessibility trusted, starting")
            started = true
            SystemGuard.start()
            controller.start()
            DictationController.shared.start()
            let args = CommandLine.arguments
            // Debug: dump the frontmost app's focused element after a delay, then quit.
            if let i = args.firstIndex(of: "--inspect-focus"), i + 1 < args.count, let delay = Double(args[i + 1]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    var out = ""
                    if let app = NSWorkspace.shared.frontmostApplication {
                        let appEl = AXUIElementCreateApplication(app.processIdentifier)
                        out += "app: \(app.bundleIdentifier ?? "?")\n"
                        if let el = AX.element(appEl, kAXFocusedUIElementAttribute) {
                            var names: CFArray?
                            AXUIElementCopyAttributeNames(el, &names)
                            for n in (names as? [String] ?? []) {
                                let v = AX.value(el, n).map { String(String(describing: $0).prefix(120)) } ?? "nil"
                                out += "  \(n) = \(v)\n"
                            }
                        } else { out += "  no focused element\n" }
                    }
                    try? out.write(toFile: NSHomeDirectory() + "/Library/Logs/Quill/inspect-focus.txt", atomically: true, encoding: .utf8)
                    NSApp.terminate(nil)
                }
                return
            }
            if let i = args.firstIndex(of: "--selftest"), i + 1 < args.count {
                let dir = URL(fileURLWithPath: args[i + 1])
                Task { await SelfTest(quill: controller, audioDir: dir).run() }
            }
            return
        }
        if prompt { Log.system.notice("waiting for accessibility permission") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            onMainThread { self?.waitForAccessibility(prompt: false) }
        }
    }

    /// Make sure the configured model exists; fall back to the best one installed. A user who
    /// chose "None" keeps it.
    private func prepareModel() async {
        await ModelCatalog.shared.refresh()
        let models = ModelCatalog.shared.writingModels
        let preferred = ["qwen3.5:9b", "qwen3:8b", "gemma3:12b", "llama3.1:8b", "qwen3.5:4b", "gemma3:4b"]
        if !models.isEmpty, !Settings.shared.model.isEmpty, !models.contains(Settings.shared.model) {
            Settings.shared.model = preferred.first(where: models.contains)
                ?? models.first(where: { !$0.contains("coder") && !$0.contains("embed") }) ?? models[0]
        }
        // No warm-up: the model loads on first use, so an idle Quill holds no model memory.
    }

    /// The first time Quill runs from /Applications, register it as a login item (like Grammarly).
    private func enableLaunchAtLoginOnFirstInstall() {
        let key = "didOfferLaunchAtLogin"
        guard Bundle.main.bundlePath.hasPrefix("/Applications/"), !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        try? SMAppService.mainApp.register()
    }

    func applicationWillTerminate(_ notification: Notification) {
        DictationController.shared.shutdown()
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === writingModelMenu || menu === cleanupModelMenu { return buildModelMenu(menu) }
        menu.removeAllItems()
        // Pick up models pulled or removed since; the submenus read the list when opened.
        Task { await ModelCatalog.shared.refresh() }
        let s = Settings.shared
        let title = NSMenuItem(title: "Quill · \(s.model.isEmpty ? "spell check only" : s.model)", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        if !AX.isTrusted(prompt: false) {
            menu.addItem(item("Grant Accessibility Access…", #selector(openAccessibility)))
        }
        menu.addItem(item("Open Quill Hub…", #selector(openHub), key: ","))
        menu.addItem(item(SystemGuard.isPaused ? "Resume Quill (⌃⌥⌘P)" : "Pause Everything (⌃⌥⌘P)", #selector(togglePause)))
        if SystemGuard.isLowMemory {
            let low = NSMenuItem(title: "⚠︎ Low memory: AI checks paused", action: nil, keyEquivalent: "")
            low.isEnabled = false
            menu.addItem(low)
        }
        menu.addItem(.separator())
        let d = DictationStore.shared.data
        menu.addItem(item("Voice Dictation (hold \(d.key.rawValue))", #selector(toggleDictation), on: d.enabled))
        menu.addItem(item("Dictation Sounds", #selector(toggleSounds), on: d.playSounds))
        menu.addItem(item("Writing Assistant", #selector(toggleEnabled), on: s.enabled))
        menu.addItem(item("Show Clarity Suggestions (blue)", #selector(toggleSuggestions), on: s.showSuggestions))
        if let app = lastExternalApp, let id = app.bundleIdentifier {
            let builtIn = Settings.defaultExcluded.contains(id) || Settings.excludedPrefixes.contains { id.hasPrefix($0) }
            let it = item("Disable in \(app.localizedName ?? id)", #selector(toggleApp), on: s.isExcluded(id))
            it.isEnabled = !builtIn
            menu.addItem(it)
        }
        menu.addItem(submenu("Writing Model", writingModelMenu))
        menu.addItem(submenu("Dictation Cleanup Model", cleanupModelMenu))
        menu.addItem(item("Re-check Current Text", #selector(recheck)))
        menu.addItem(item("Open at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))
        menu.addItem(.separator())
        menu.addItem(item("Quit Quill", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, on: Bool = false, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        it.state = on ? .on : .off
        return it
    }

    private func submenu(_ title: String, _ sub: NSMenu) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.submenu = sub
        return it
    }

    /// Installed Ollama models, plus "None" (and "Same as writing model" for cleanup).
    private func buildModelMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let catalog = ModelCatalog.shared
        let writing = menu === writingModelMenu
        let current = writing ? Settings.shared.model : DictationStore.shared.data.cleanupModel
        func add(_ title: String, _ tag: String) {
            let it = item(title, #selector(chooseModel(_:)), on: current == tag)
            it.representedObject = tag
            menu.addItem(it)
        }
        if writing {
            add("None (spell check only)", "")
        } else {
            add("Same as Writing Model", "")
            add("None (no AI cleanup)", DictationData.noModel)
        }
        menu.addItem(.separator())
        let available = writing ? catalog.writingModels : catalog.installed
        for m in available { add(m, m) }
        if !current.isEmpty, current != DictationData.noModel, !available.contains(current) {
            add("\(current) (not installed)", current)
        }
        if available.isEmpty {
            let none = NSMenuItem(title: "No models found — is Ollama running?", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
    }

    @objc private func chooseModel(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        if sender.menu === writingModelMenu { ModelCatalog.shared.setWritingModel(name) }
        else { ModelCatalog.shared.setCleanupModel(name) }
    }

    @objc private func openHub() { HubWindowController.shared.show() }
    @objc private func togglePause() { SystemGuard.togglePause() }
    @objc private func toggleDictation() {
        DictationStore.shared.data.enabled.toggle()
        DictationController.shared.applySettings()
    }
    @objc private func toggleSounds() { DictationStore.shared.data.playSounds.toggle() }
    @objc private func toggleEnabled() { controller.setEnabled(!Settings.shared.enabled) }
    @objc private func toggleSuggestions() {
        Settings.shared.showSuggestions.toggle()
        controller.recheck()
    }
    @objc private func toggleApp() {
        guard let id = lastExternalApp?.bundleIdentifier else { return }
        var set = Settings.shared.userExcluded
        if set.contains(id) { set.remove(id) } else { set.insert(id) }
        Settings.shared.userExcluded = set
    }
    @objc private func recheck() { controller.recheck() }
    @objc private func toggleLogin() {
        if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
        else { try? SMAppService.mainApp.register() }
    }
    @objc private func openAccessibility() {
        _ = AX.isTrusted(prompt: true)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

MainActor.assumeIsolated {
    // Debug: `Quill --dictate-file audio.wav [App Name] [Category]` runs transcription + cleanup and prints.
    let args = CommandLine.arguments
    if let i = args.firstIndex(of: "--dictate-file"), i + 1 < args.count {
        let file = URL(fileURLWithPath: args[i + 1])
        let appName = i + 2 < args.count ? args[i + 2] : "Notes"
        let category = i + 3 < args.count ? AppCategory(rawValue: args[i + 3]) ?? .other : .other
        Task { @MainActor in
            let data = DictationStore.shared.data
            WhisperTranscriber.shared.ensureRunning(model: data.whisperModel)
            defer { WhisperTranscriber.shared.stop(); exit(0) }
            guard let wav = try? Data(contentsOf: file), wav.count > 44 else { print("bad file"); return }
            let pcm = wav.dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }.map { Float($0) / 32768 }
            let t0 = Date()
            let raw = (try? await WhisperTranscriber.shared.transcribe(pcm, language: data.language, vocabulary: data.dictionary)) ?? "<transcription failed>"
            let t1 = Date()
            let model = ModelCatalog.shared.cleanupModel
            let ctx = DictationContext(appName: appName, category: category, textBefore: "")
            let out = await Refiner.refine(raw, context: ctx, data: data, model: model)
            print("RAW (\(String(format: "%.2f", t1.timeIntervalSince(t0)))s): \(raw)")
            print("OUT (\(String(format: "%.2f", Date().timeIntervalSince(t1)))s, \(model ?? "no model")):\n\(out)")
        }
        RunLoop.main.run()
    }
    // Debug/benchmark: run Quill's real grammar check or dictation cleanup on text, print JSON.
    //   Quill --check-text <model> "<sentence>"
    //   Quill --refine-text <model> <Category> "<transcript>"
    if let i = args.firstIndex(where: { $0 == "--check-text" || $0 == "--refine-text" }), i + 2 < args.count {
        let mode = args[i], model = args[i + 1]
        Task { @MainActor in
            defer { exit(0) }
            let t0 = Date()
            var result: [String: Any] = [:]
            if mode == "--check-text" {
                let sentence = args[i + 2]
                do {
                    let issues = try await OllamaClient.shared.check(sentence, model: model)
                    result["issues"] = issues.map { ["original": $0.original, "replacement": $0.replacement,
                                                     "kind": $0.kind == .error ? "E" : "S", "message": $0.message,
                                                     "location": $0.range.location, "length": $0.range.length] }
                } catch { result["error"] = "\(error)" }
            } else if i + 3 < args.count {
                let category = AppCategory(rawValue: args[i + 2]) ?? .other
                var data = args.contains("--current-profile") ? DictationStore.shared.data : DictationData()
                data.cleanup = .light
                let ctx = DictationContext(appName: "Notes", category: category, textBefore: "")
                result["output"] = await Refiner.refine(args[i + 3], context: ctx, data: data, model: model,
                                                         fallbackModel: args.contains("--no-fallback") ? nil : Settings.shared.model)
            }
            result["ms"] = Int(Date().timeIntervalSince(t0) * 1000)
            let json = try! JSONSerialization.data(withJSONObject: result)
            print(String(data: json, encoding: .utf8)!)
        }
        RunLoop.main.run()
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

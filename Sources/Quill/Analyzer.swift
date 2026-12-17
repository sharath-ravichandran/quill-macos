import AppKit
import NaturalLanguage

/// Turns the focused field's text into issues.
///
/// Two layers, merged per sentence:
///  1. NSSpellChecker — instant, runs on every keystroke.
///  2. The local LLM — runs per sentence after a short typing pause, results cached by sentence
///     text, so editing one sentence only re-checks that sentence.
/// While a sentence waits for the model, issues from its previous version are carried over
/// (shifted to follow the edit) so underlines don't flicker.
@MainActor
final class Analyzer {
    var onUpdate: (() -> Void)?

    private(set) var text = ""
    private(set) var issues: [Issue] = []
    private(set) var lastError: String?
    var isChecking: Bool { inflight != nil || (!Settings.shared.model.isEmpty && !pendingSentences().isEmpty) }

    private var sentences: [(range: NSRange, text: String)] = []
    private var selection: NSRange?
    private var visibleRange: NSRange?
    private var stale: [Issue] = []

    private var modelCache: [String: [RelativeIssue]] = [:]
    private var spellCache: [String: [RelativeIssue]] = [:]
    private var ignored = Set<String>()
    private var checkTask: Task<Void, Never>?
    private(set) var accepted: [Issue] = []
    private var expectedText: String?
    private var inflight: String?
    private var debounce: DispatchWorkItem?
    private let spellTag = NSSpellChecker.uniqueSpellDocumentTag()

    func cancelCheck() {
        checkTask?.cancel()
        checkTask = nil
        inflight = nil
        debounce?.cancel()
        debounce = nil
    }

    func reset() {
        cancelCheck()
        accepted = []
        expectedText = nil
        text = ""; issues = []; sentences = []; stale = []; selection = nil
        onUpdate?()
    }

    func update(text newText: String, selection: NSRange?, visibleRange: NSRange?) {
        let selectionChanged = selection != self.selection
        self.selection = selection
        self.visibleRange = visibleRange
        guard newText != text else {
            if selectionChanged { recompute() }  // caret left a word: its spelling issue may now show
            return
        }
        // AX may report several back-to-front fixes in one snapshot.
        let expected = expectedText ?? text
        if expected != newText {
            accepted = Self.remap(accepted, from: expected, to: newText)
        }
        expectedText = nil
        stale = Self.remap(issues, from: text, to: newText)
        text = newText
        sentences = Self.splitSentences(newText)
        if let inflight, !sentences.contains(where: { $0.text == inflight }) { cancelCheck() }
        recompute()
        scheduleModelCheck(delay: 0.4)
    }

    /// The user accepted or dismissed something; forget it locally until the text catches up.
    func remove(_ issue: Issue, ignore: Bool) {
        if ignore, let s = sentence(containing: issue.range) {
            ignored.insert(ignoreKey(s.text, issue.original))
        }
        if !ignore {
            let base = (expectedText ?? text) as NSString
            if issue.range.end <= base.length, base.substring(with: issue.range) == issue.original {
                let edited = base.replacingCharacters(in: issue.range, with: issue.replacement)
                accepted = Self.remap(accepted, from: base as String, to: edited)
                var anchor = issue
                anchor.range.length = issue.replacement.utf16.count
                accepted.append(anchor)
                expectedText = edited
            }
        }
        issues.removeAll { $0.id == issue.id }
        stale.removeAll { $0.range == issue.range }
        onUpdate?()
    }

    func learn(_ word: String) {
        NSSpellChecker.shared.learnWord(word)
        spellCache.removeAll()
        recompute()
    }

    func recheckAll() {
        cancelCheck()
        accepted = []
        expectedText = nil
        stale = []
        modelCache.removeAll(); spellCache.removeAll()
        recompute()
        scheduleModelCheck(delay: 0)
    }

    /// Model checks were held back (memory pressure, pause); pick up the sentences still waiting.
    func resume() {
        scheduleModelCheck(delay: 0)
    }

    // MARK: Merging

    private func recompute() {
        var out: [Issue] = []
        let caret = (selection?.length == 0) ? selection?.location : nil
        for s in sentences {
            let spell = spellIssues(for: s.text)
            var rel: [RelativeIssue]
            if let model = modelCache[s.text] {
                rel = model + spell.filter { sp in !model.contains { $0.range.overlaps(sp.range) } }
                for i in rel { out.append(absolute(i, offset: s.range.location)) }
            } else {
                // Not checked by the model yet: spelling now + carried-over issues from the old text.
                let carried = stale.filter { NSIntersectionRange($0.range, s.range).length == $0.range.length && $0.source == .model }
                rel = spell.filter { sp in !carried.contains { $0.range.overlaps(NSRange(location: sp.range.location + s.range.location, length: sp.range.length)) } }
                for i in rel { out.append(absolute(i, offset: s.range.location)) }
                out.append(contentsOf: carried)
            }
        }
        let showSuggestions = Settings.shared.showSuggestions
        issues = out.filter { issue in
            if accepted.contains(where: { $0.range.overlaps(issue.range) }) { return false }
            if issue.kind == .suggestion && !showSuggestions { return false }
            // Don't nag about the word the user is still typing.
            if issue.source == .spelling, let c = caret, c >= issue.range.location, c <= issue.range.end { return false }
            if let s = sentence(containing: issue.range), ignored.contains(ignoreKey(s.text, issue.original)) { return false }
            return true
        }.sorted { $0.range.location < $1.range.location }
        onUpdate?()
    }

    private func absolute(_ r: RelativeIssue, offset: Int) -> Issue {
        Issue(range: NSRange(location: r.range.location + offset, length: r.range.length),
              original: r.original, replacement: r.replacement, kind: r.kind, message: r.message, source: r.source)
    }

    private func sentence(containing range: NSRange) -> (range: NSRange, text: String)? {
        sentences.first { $0.range.location <= range.location && range.end <= $0.range.end }
    }

    private func ignoreKey(_ sentence: String, _ original: String) -> String { sentence + "\u{1}" + original }

    // MARK: Model queue

    private func pendingSentences() -> [(range: NSRange, text: String)] {
        let candidates = sentences.filter { modelCache[$0.text] == nil }
        // In long documents only check what's on screen (plus a margin).
        guard text.utf16.count > 4000, let v = visibleRange, v.length > 0 else { return candidates }
        let window = NSRange(location: max(0, v.location - 500), length: v.length + 1000)
        return candidates.filter { $0.range.overlaps(window) }
    }

    private func scheduleModelCheck(delay: TimeInterval) {
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            onMainThread {
                self?.debounce = nil
                self?.checkNext()
            }
        }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func checkNext() {
        guard inflight == nil, debounce == nil else { return }
        // Under memory pressure, or with no writing model selected, only the (free) spell checker runs.
        guard !SystemGuard.isLowMemory, !SystemGuard.isDictating, !SystemGuard.isPaused else { onUpdate?(); return }
        let model = Settings.shared.model
        guard !model.isEmpty else { lastError = nil; onUpdate?(); return }
        let pending = pendingSentences()
        guard !pending.isEmpty else { onUpdate?(); return }
        // The sentence the user is working in comes first, then top to bottom.
        let caret = selection?.location ?? 0
        let next = pending.first { $0.range.location <= caret && caret <= $0.range.end } ?? pending[0]
        inflight = next.text
        onUpdate?()
        checkTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            var ok = true
            do {
                let result = try await OllamaClient.shared.check(next.text, model: model)
                guard !Task.isCancelled else { return }
                // The user switched models mid-check: don't cache the old model's answer.
                guard model == Settings.shared.model else { self.inflight = nil; self.checkNext(); return }
                if self.modelCache.count > 2000 { self.modelCache.removeAll() }
                self.modelCache[next.text] = result
                self.lastError = nil
            } catch {
                guard !Task.isCancelled else { return }
                ok = false
                self.lastError = "Can't reach Ollama (\(model)). Is it running?"
            }
            self.inflight = nil
            self.recompute()
            if ok {
                self.checkNext()
            } else {
                // Ollama may just be starting; try again shortly.
                self.scheduleModelCheck(delay: 10)
            }
        }
    }

    // MARK: Spelling

    private func spellIssues(for sentence: String) -> [RelativeIssue] {
        if let cached = spellCache[sentence] { return cached }
        let checker = NSSpellChecker.shared
        let ns = sentence as NSString
        let results = checker.check(sentence, range: NSRange(location: 0, length: ns.length),
                                    types: NSTextCheckingResult.CheckingType.spelling.rawValue,
                                    options: nil, inSpellDocumentWithTag: spellTag,
                                    orthography: nil, wordCount: nil)
        let issues: [RelativeIssue] = results.compactMap { r in
            guard r.resultType == .spelling else { return nil }
            let word = ns.substring(with: r.range)
            let guess = checker.guesses(forWordRange: r.range, in: sentence, language: checker.language(),
                                        inSpellDocumentWithTag: spellTag)?.first ?? ""
            return RelativeIssue(range: r.range, original: word, replacement: guess, kind: .error,
                                 message: "Possible spelling mistake", source: .spelling)
        }
        spellCache[sentence] = issues
        if spellCache.count > 2000 { spellCache.removeAll() }
        return issues
    }

    // MARK: Text helpers

    /// Sentences with their UTF-16 ranges, trimmed of surrounding whitespace.
    nonisolated static func splitSentences(_ text: String) -> [(range: NSRange, text: String)] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        let ns = text as NSString
        var out: [(NSRange, String)] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { r, _ in
            let nr = NSRange(r, in: text)
            // NLTokenizer can merge lines; split on newlines ourselves.
            var lineStart = nr.location
            let chunk = ns.substring(with: nr) as NSString
            for line in chunk.components(separatedBy: "\n") {
                let len = (line as NSString).length
                let lr = trimmed(NSRange(location: lineStart, length: len), in: ns)
                if lr.length >= 2, ns.substring(with: lr).contains(where: \.isLetter) {
                    out.append((lr, ns.substring(with: lr)))
                }
                lineStart += len + 1
            }
            return true
        }
        return out
    }

    nonisolated private static func trimmed(_ r: NSRange, in ns: NSString) -> NSRange {
        var start = r.location, end = r.end
        let ws = CharacterSet.whitespacesAndNewlines
        while start < end, let u = UnicodeScalar(ns.character(at: start)), ws.contains(u) { start += 1 }
        while end > start, let u = UnicodeScalar(ns.character(at: end - 1)), ws.contains(u) { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    /// Shift issue ranges across an edit (common prefix/suffix diff); drop ones the edit touched.
    nonisolated static func remap(_ issues: [Issue], from old: String, to new: String) -> [Issue] {
        let a = Array(old.utf16), b = Array(new.utf16)
        var p = 0
        while p < a.count, p < b.count, a[p] == b[p] { p += 1 }
        var s = 0
        while s < a.count - p, s < b.count - p, a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
        let oldEditEnd = a.count - s, delta = b.count - a.count
        return issues.compactMap { i in
            if i.range.end <= p { return i }
            if i.range.location >= oldEditEnd {
                var j = i
                j.range.location += delta
                return j
            }
            return nil
        }
    }
}

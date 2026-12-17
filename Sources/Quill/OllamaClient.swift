import Foundation

/// Talks to a local Ollama server. Uses a compact line format instead of JSON because output
/// tokens dominate latency: one issue costs ~15 tokens instead of ~60.
final class OllamaClient {
    static let shared = OllamaClient()

    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 90
        return URLSession(configuration: c)
    }()

    static let checkPrompt = """
    Proofread once. Return NONE for correct text. Otherwise output only one line per independent fix:
    E|exact original|replacement|brief reason
    E fixes definite grammar, spelling, punctuation or capitalization errors. Use S only for genuinely unclear wording. Avoid optional polish, synonyms and changes of tone.
    Copy the shortest unique whole-word span. Combine related changes so all fixes work together. Never overlap fixes. Preserve meaning, dialect, names, URLs and code. Allow unfinished sentences.
    """

    enum RewriteStyle: String, CaseIterable {
        case improve = "Improve", formal = "Formal", friendly = "Friendly", concise = "Concise", fix = "Fix only"

        var instruction: String {
            switch self {
            case .improve: return "Rewrite the text so it is clear, fluent and well written."
            case .formal: return "Rewrite the text in a polished, professional, formal tone."
            case .friendly: return "Rewrite the text in a warm, friendly, conversational tone."
            case .concise: return "Rewrite the text to be as concise as possible."
            case .fix: return "Fix only spelling, grammar and punctuation errors. Change nothing else."
            }
        }
    }

    // MARK: Requests

    /// Checks one sentence. Returns issues relative to the sentence.
    func check(_ sentence: String, model: String) async throws -> [RelativeIssue] {
        if Proofreading.supports(sentence) {
            let corrected = try await chat(model: model, system: Proofreading.prompt, user: sentence, maxTokens: 192)
            return Proofreading.edits(corrected, in: sentence)
        }
        let out = try await chat(model: model, system: Self.checkPrompt, user: sentence, maxTokens: min(400, max(96, sentence.utf16.count * 2)))
        return Self.parse(out, in: sentence)
    }

    func rewrite(_ text: String, style: RewriteStyle, model: String) async throws -> String {
        let system = style.instruction + " Keep the original meaning, language and formatting (line breaks, lists). Output only the rewritten text with no preamble or quotes."
        let out = try await chat(model: model, system: system, user: text, maxTokens: 2000)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// General completion used by dictation cleanup, Command Mode and Transforms.
    func complete(model: String, system: String, user: String, maxTokens: Int, timeout: TimeInterval = 90) async throws -> String {
        var out = try await chat(model: model, system: system, user: user, maxTokens: maxTokens, timeout: timeout)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Models sometimes echo our wrapper tags or wrap the answer in a code fence.
        for tag in ["<transcript>", "</transcript>", "<text>", "</text>"] {
            out = out.replacingOccurrences(of: tag, with: "")
        }
        if out.hasPrefix("```"), out.hasSuffix("```"), !user.contains("```") {
            out = String(out.dropFirst(3).dropLast(3))
            if let nl = out.firstIndex(of: "\n"), !out[..<nl].contains(" ") { out = String(out[out.index(after: nl)...]) }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func listModels() async -> [String] {
        let url = Settings.shared.ollamaURL.appendingPathComponent("api/tags")
        guard let (data, _) = try? await session.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return [] }
        return models.compactMap { m in
            let name = m["name"] as? String
            let caps = m["capabilities"] as? [String] ?? ["completion"]
            return caps.contains("completion") ? name : nil
        }.sorted()
    }

    /// Models Ollama currently holds in memory (`ollama ps`).
    func loadedModels() async -> Set<String> {
        let url = Settings.shared.ollamaURL.appendingPathComponent("api/ps")
        guard let (data, _) = try? await session.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return [] }
        return Set(models.compactMap { $0["name"] as? String })
    }

    /// Frees the model's (GPU-wired) memory right away.
    func unload(model: String) {
        var req = URLRequest(url: Settings.shared.ollamaURL.appendingPathComponent("api/generate"))
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "keep_alive": 0])
        session.dataTask(with: req).resume()
    }

    /// Loads the model into memory so the first real check is fast.
    func warmUp(model: String) {
        Task {
            guard !(await loadedModels()).contains(model) else { return }
            _ = try? await chat(model: model, system: "Reply with OK.", user: "OK", maxTokens: 1)
        }
    }

    private func chat(model: String, system: String, user: String, maxTokens: Int, timeout: TimeInterval = 90, think: Bool? = false) async throws -> String {
        var req = URLRequest(url: Settings.shared.ollamaURL.appendingPathComponent("api/chat"))
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "model": model,
            "stream": false,
            // A fixed, modest context keeps the KV cache small (16k by default would pin ~1-2 GB more),
            // and never changing it per request avoids model reloads. Unload after 10 idle minutes.
            "keep_alive": "10m",
            "options": ["temperature": 0, "num_predict": maxTokens, "num_ctx": 4096],
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
        ]
        if let think { body["think"] = think }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let t0 = Date()
        let (data, resp) = try await session.data(for: req)
        Log.llm.info("\(model, privacy: .public) \(Int(Date().timeIntervalSince(t0) * 1000))ms, \(user.count) chars in")
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        // Models without a thinking mode reject the "think" flag; retry without it.
        if status == 400, think != nil {
            return try await chat(model: model, system: system, user: user, maxTokens: maxTokens, timeout: timeout, think: nil)
        }
        guard status == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msg = json["message"] as? [String: Any],
              let content = msg["content"] as? String else {
            throw URLError(.badServerResponse)
        }
        // Never insert an answer that stopped halfway through a transcript.
        if json["done_reason"] as? String == "length" { throw URLError(.cannotDecodeContentData) }
        return Self.stripThinking(content)
    }

    // MARK: Parsing

    static func stripThinking(_ s: String) -> String {
        guard let end = s.range(of: "</think>") else { return s }
        return String(s[end.upperBound...])
    }

    static func parse(_ output: String, in sentence: String) -> [RelativeIssue] {
        let ns = sentence as NSString
        var taken: [NSRange] = []
        var issues: [RelativeIssue] = []
        for raw in output.split(whereSeparator: \.isNewline) {
            let parts = raw.split(separator: "|", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "`\""))
            }
            guard parts.count >= 3 else { continue }
            let type = parts[0].uppercased()
            guard type == "E" || type == "S" else { continue }
            let original = parts[1], replacement = parts[2]
            let message = parts.count > 3 ? parts[3...].joined(separator: " ") : ""
            guard !original.isEmpty, !replacement.isEmpty, original != replacement else { continue }
            guard !replacement.localizedCaseInsensitiveContains("return NONE for correct text"),
                  replacement != "NONE" else { continue }
            guard let range = locate(original, in: ns, avoiding: taken) else { continue }
            let actual = ns.substring(with: range)
            if actual == replacement { continue }
            taken.append(range)
            // Small mechanical fixes (case, apostrophes, punctuation, spacing) are always errors,
            // even when the model calls them suggestions.
            let kind: IssueKind = (type == "E" || normalized(actual) == normalized(replacement)) ? .error : .suggestion
            issues.append(RelativeIssue(range: range, original: actual, replacement: replacement,
                                        kind: kind, message: message.isEmpty ? defaultMessage(kind) : message,
                                        source: .model))
        }
        return issues
    }

    private static func locate(_ needle: String, in hay: NSString, avoiding taken: [NSRange]) -> NSRange? {
        for options: NSString.CompareOptions in [[], [.caseInsensitive]] {
            var search = NSRange(location: 0, length: hay.length)
            while true {
                let r = hay.range(of: needle, options: options, range: search)
                if r.location == NSNotFound { break }
                // Don't turn "he" into a match inside "the".
                let words = CharacterSet.alphanumerics
                let left = r.location > 0 && hay.rangeOfCharacter(from: words, options: [], range: NSRange(location: r.location - 1, length: 1)).location != NSNotFound
                let right = r.end < hay.length && hay.rangeOfCharacter(from: words, options: [], range: NSRange(location: r.end, length: 1)).location != NSNotFound
                let partial = (left && needle.first?.isLetter == true) || (right && needle.last?.isLetter == true)
                if !partial && !taken.contains(where: { $0.overlaps(r) }) { return r }
                search = NSRange(location: r.end, length: hay.length - r.end)
            }
        }
        return nil
    }

    private static func normalized(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func defaultMessage(_ kind: IssueKind) -> String {
        kind == .error ? "Correct this error" : "Improve clarity"
    }
}

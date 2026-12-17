import AVFoundation
import Foundation
import Speech

protocol Transcriber {
    /// `vocabulary` biases recognition towards the user's dictionary words.
    func transcribe(_ samples: [Float], language: String, vocabulary: [String]) async throws -> String
}

struct TranscriptionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - whisper.cpp

/// Runs `whisper-server` as a child process (model stays loaded, ~1 s per utterance on an
/// M-series GPU) and talks to it over localhost HTTP.
final class WhisperTranscriber: Transcriber {
    static let shared = WhisperTranscriber()
    static let port = 8178

    private var process: Process?
    private var loadedModel: String?
    /// The server has answered at least once with the current model loaded.
    private(set) var isReady = false
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 120
        return URLSession(configuration: c)
    }()

    static var binary: String? {
        ["/opt/homebrew/bin/whisper-server", "/usr/local/bin/whisper-server"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    static func modelURL(_ name: String) -> URL { DictationStore.modelsDir.appendingPathComponent(name) }

    static func isAvailable(model: String) -> Bool {
        binary != nil && FileManager.default.fileExists(atPath: modelURL(model).path)
    }

    /// Starts the server if it isn't already running with `model`.
    func ensureRunning(model: String) {
        if loadedModel == model, process?.isRunning == true { return }
        stop()
        guard let bin = Self.binary, Self.isAvailable(model: model) else { return }
        // Clean up a server orphaned by a previous crash.
        let kill = Process()
        kill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        kill.arguments = ["-f", "whisper-server.*--port \(Self.port)"]
        try? kill.run(); kill.waitUntilExit()

        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-m", Self.modelURL(model).path, "--host", "127.0.0.1", "--port", "\(Self.port)",
                       "-t", "\(max(2, ProcessInfo.processInfo.activeProcessorCount / 2))", "-sns", "-nt"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            process = p
            loadedModel = model
        } catch {
            process = nil
        }
    }

    var isRunning: Bool { process?.isRunning == true }

    func stop() {
        isReady = false
        process?.terminate()
        process = nil
        loadedModel = nil
    }

    func transcribe(_ samples: [Float], language: String, vocabulary: [String]) async throws -> String {
        guard !vocabulary.isEmpty else { return try await request(samples, language: language, prompt: nil) }
        let prompt = "Vocabulary: " + vocabulary.prefix(80).joined(separator: ", ") + "."
        let text = try await request(samples, language: language, prompt: prompt)
        // On short or quiet audio Whisper tends to "transcribe" its prompt; redo it without one.
        if Self.echoesPrompt(text, vocabulary: vocabulary) {
            return try await request(samples, language: language, prompt: nil)
        }
        return text
    }

    /// True when the output looks like the vocabulary prompt rather than speech: it repeats the
    /// "Vocabulary:" label, or is mostly a run of dictionary terms.
    static func echoesPrompt(_ text: String, vocabulary: [String]) -> Bool {
        let t = Refiner.normalize(text)
        if t.hasPrefix("vocabulary") { return true }
        let words = t.split(separator: " ").count
        let terms = vocabulary.map(Refiner.normalize).filter { !$0.isEmpty && t.range(of: "\\b" + NSRegularExpression.escapedPattern(for: $0) + "\\b", options: .regularExpression) != nil }
        let termWords = terms.reduce(0) { $0 + $1.split(separator: " ").count }
        return terms.count >= 3 && Double(termWords) >= Double(words) * 0.6
    }

    // Leave ample silence around short clips. Always reset the server's
    // per-request override for longer audio and untested model variants.
    static func audioContext(samples: Int, model: String?, language: String) -> Int {
        guard model == "ggml-large-v3-turbo-q5_0.bin", language == "en",
              samples > 0, samples <= 8 * 16_000 else { return 0 }
        return 750
    }

    private func request(_ samples: [Float], language: String, prompt: String?) async throws -> String {
        let url = URL(string: "http://127.0.0.1:\(Self.port)/inference")!
        let boundary = "quill-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("response_format", "json")
        field("temperature", "0")
        field("language", language.isEmpty ? "auto" : language)
        field("no_timestamps", "true")
        field("audio_ctx", String(Self.audioContext(samples: samples.count, model: loadedModel, language: language)))
        if let prompt { field("prompt", prompt) }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(AudioRecorder.wav(samples))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        // Right after it starts, the server spends ~5–15 s loading the model. Wait for it rather
        // than falling back to Apple's recognizer, which made the first dictations fail.
        var lastError: Error = TranscriptionError(message: "Whisper server not running")
        let deadline = Date().addingTimeInterval(60)
        for attempt in 0... {
            if attempt > 0, Date() > deadline || !isRunning { break }
            do {
                let (data, resp) = try await session.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let text = json["text"] as? String else {
                    throw TranscriptionError(message: "Whisper returned an error")
                }
                isReady = true
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                lastError = error
                if attempt == 0 { await MainActor.run { DictationController.shared.ensureWhisper() } }
                try await Task.sleep(for: .milliseconds(400))
            }
        }
        throw lastError
    }
}

// MARK: - Apple SpeechAnalyzer (macOS 26+)

/// Apple's on-device recognizer. No setup beyond a one-time language asset download, used
/// when whisper.cpp isn't installed.
final class AppleTranscriber: Transcriber {
    static let shared = AppleTranscriber()

    func transcribe(_ samples: [Float], language: String, vocabulary: [String]) async throws -> String {
        guard #available(macOS 26, *) else { throw TranscriptionError(message: "Apple transcription needs macOS 26") }
        let wanted = Locale(identifier: language.isEmpty || language == "auto" ? Locale.current.identifier : language)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw TranscriptionError(message: "Language not supported by Apple transcription")
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await req.downloadAndInstall()
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("quill-\(UUID().uuidString).wav")
        try AudioRecorder.wav(samples).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url)

        let context = AnalysisContext()
        if !vocabulary.isEmpty { context.contextualStrings = [.general: Array(vocabulary.prefix(100))] }
        let analyzer = try await SpeechAnalyzer(inputAudioFile: file, modules: [transcriber],
                                                analysisContext: context, finishAfterFile: true)
        _ = analyzer
        var text = ""
        for try await result in transcriber.results where result.isFinal {
            text += String(result.text.characters)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

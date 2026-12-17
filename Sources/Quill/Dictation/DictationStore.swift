import Foundation
import Combine

/// How much the LLM edits a dictation (mirrors Wispr Flow's Auto Cleanup).
enum CleanupLevel: String, Codable, CaseIterable, Identifiable {
    case none = "None", light = "Light", medium = "Medium"
    var id: String { rawValue }
    var blurb: String {
        switch self {
        case .none: return "Paste the raw transcript, exactly as heard."
        case .light: return "Fix grammar and punctuation, remove hesitations like um and uh, and keep your slang and tone."
        case .medium: return "Also rephrase for clarity and concision, keeping your meaning."
        }
    }
}

/// Where you're dictating, which decides the style that applies.
enum AppCategory: String, Codable, CaseIterable, Identifiable {
    case personal = "Personal", work = "Work", email = "Email", code = "Code", other = "Other"
    var id: String { rawValue }
    var examples: String {
        switch self {
        case .personal: return "Messages, WhatsApp, Telegram, Signal, Discord"
        case .work: return "Slack, Teams, Webex, Notion, Linear, Jira"
        case .email: return "Mail, Outlook, Gmail, Superhuman, Spark"
        case .code: return "IDEs, terminals, AI assistants"
        case .other: return "Everything else"
        }
    }
    var styles: [WritingStyle] {
        switch self {
        case .personal: return [.formal, .casual, .veryCasual]
        case .work, .email, .other: return [.formal, .casual, .excited]
        case .code: return [.formal, .casual]
        }
    }
}

enum WritingStyle: String, Codable, CaseIterable, Identifiable {
    case formal = "Formal", casual = "Casual", veryCasual = "very casual", excited = "Excited!"
    var id: String { rawValue }
    var blurb: String {
        switch self {
        case .formal: return "Caps + full punctuation"
        case .casual: return "Caps + lighter punctuation"
        case .veryCasual: return "no caps, minimal punctuation"
        case .excited: return "More exclamation points!"
        }
    }
}

enum DictationKey: String, Codable, CaseIterable, Identifiable {
    case fn = "fn (🌐)", rightOption = "Right ⌥ Option", rightCommand = "Right ⌘ Command", rightControl = "Right ⌃ Control"
    var id: String { rawValue }
    var keyCode: UInt16 {
        switch self {
        case .fn: return 63
        case .rightOption: return 61
        case .rightCommand: return 54
        case .rightControl: return 62
        }
    }
}

/// Which microphone dictation records from.
enum MicChoice: String, Codable, CaseIterable, Identifiable {
    /// A Bluetooth headset mic sends ~0.5 s of silence while it switches to its call profile
    /// (clipping the first words) and drops the headphones to call quality, so use the built-in
    /// mic when the system default input is Bluetooth.
    case automatic = "Automatic (built-in mic with Bluetooth headsets)"
    case systemDefault = "System default input"
    var id: String { rawValue }
}

enum STTEngine: String, Codable, CaseIterable, Identifiable {
    case whisper = "Whisper (whisper.cpp)", apple = "Apple on-device"
    var id: String { rawValue }
}

struct Replacement: Codable, Identifiable, Hashable {
    var id = UUID()
    var from: String
    var to: String
}

struct Snippet: Codable, Identifiable, Hashable {
    var id = UUID()
    var trigger: String
    var expansion: String
}

/// A rewrite you trigger with ⌥ + number on selected text (or the whole field).
struct Transform: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var prompt: String
    /// 1...9 → ⌥1...⌥9
    var slot: Int
}

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var date = Date()
    var app: String
    var raw: String
    var cleaned: String
    var seconds: Double
    var command: Bool = false
    var words: Int { cleaned.split { $0.isWhitespace }.count }
}

struct DictationData: Codable {
    var enabled = true
    var key: DictationKey = .fn
    var engine: STTEngine = .whisper
    var language = "en"
    var whisperModel = "ggml-large-v3-turbo-q5_0.bin"
    var cleanupModel = ""            // empty → same as the writing model; `noModel` → no AI cleanup
    var cleanup: CleanupLevel = .light
    var smartFormatting = true
    var playSounds = true
    var microphone: MicChoice = .automatic
    var styles: [AppCategory: WritingStyle] = [.personal: .casual, .work: .casual, .email: .formal,
                                                .code: .casual, .other: .casual]
    var dictionary: [String] = []
    var replacements: [Replacement] = []
    var snippets: [Snippet] = []
    var transforms: [Transform] = DictationData.defaultTransforms
    var history: [HistoryEntry] = []

    static let defaultTransforms: [Transform] = [
        Transform(name: "Polish", prompt: "Polish this draft: make it more concise, reword for clarity, reorder for readability and add structure where it helps, while keeping the author's tone.", slot: 1),
        Transform(name: "Prompt Engineer", prompt: "Turn these loosely spoken ideas into a clear, well-structured prompt for an AI assistant, with context, the task, constraints and the desired output format.", slot: 2),
    ]

    static let noModel = "none"

    init() {}

    // Tolerate missing keys so new settings don't wipe saved data.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DictationData()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        key = try c.decodeIfPresent(DictationKey.self, forKey: .key) ?? d.key
        engine = try c.decodeIfPresent(STTEngine.self, forKey: .engine) ?? d.engine
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? d.language
        whisperModel = try c.decodeIfPresent(String.self, forKey: .whisperModel) ?? d.whisperModel
        cleanupModel = try c.decodeIfPresent(String.self, forKey: .cleanupModel) ?? d.cleanupModel
        cleanup = try c.decodeIfPresent(CleanupLevel.self, forKey: .cleanup) ?? d.cleanup
        smartFormatting = try c.decodeIfPresent(Bool.self, forKey: .smartFormatting) ?? d.smartFormatting
        playSounds = try c.decodeIfPresent(Bool.self, forKey: .playSounds) ?? d.playSounds
        microphone = try c.decodeIfPresent(MicChoice.self, forKey: .microphone) ?? d.microphone
        styles = try c.decodeIfPresent([AppCategory: WritingStyle].self, forKey: .styles) ?? d.styles
        dictionary = try c.decodeIfPresent([String].self, forKey: .dictionary) ?? []
        replacements = try c.decodeIfPresent([Replacement].self, forKey: .replacements) ?? []
        snippets = try c.decodeIfPresent([Snippet].self, forKey: .snippets) ?? []
        transforms = try c.decodeIfPresent([Transform].self, forKey: .transforms) ?? d.transforms
        history = try c.decodeIfPresent([HistoryEntry].self, forKey: .history) ?? []
    }
}

/// Observable, auto-saving store for everything dictation-related.
@MainActor
final class DictationStore: ObservableObject {
    static let shared = DictationStore()

    @Published var data: DictationData { didSet { scheduleSave() } }

    nonisolated static let supportDir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Quill", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    nonisolated static var modelsDir: URL { supportDir.appendingPathComponent("models", isDirectory: true) }
    private static var file: URL { supportDir.appendingPathComponent("dictation.json") }

    private var saveWork: DispatchWorkItem?

    private init() {
        if let d = try? Data(contentsOf: Self.file), let decoded = try? JSONDecoder().decode(DictationData.self, from: d) {
            data = decoded
        } else {
            data = DictationData()
        }
    }

    func addHistory(_ e: HistoryEntry) {
        data.history.insert(e, at: 0)
        if data.history.count > 500 { data.history.removeLast(data.history.count - 500) }
    }

    var totalWords: Int { data.history.reduce(0) { $0 + $1.words } }
    var averageWPM: Int {
        let secs = data.history.reduce(0) { $0 + $1.seconds }
        return secs > 5 ? Int(Double(totalWords) / (secs / 60)) : 0
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, let d = try? JSONEncoder().encode(self.data) else { return }
            try? d.write(to: Self.file, options: .atomic)
        }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }
}

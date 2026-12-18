import Foundation

/// The Ollama models installed on this Mac, and which of them Quill uses. Switching a model
/// unloads the old one (unless the other role still uses it), so only models in use stay resident.
@MainActor
final class ModelCatalog: ObservableObject {
    static let shared = ModelCatalog()

    @Published private(set) var installed: [String] = []
    var writingModels: [String] { installed.filter { $0 != Refiner.spokenlyModel } }

    /// Called after the writing model changes: cached checks came from the old model.
    var onWritingModelChange: (() -> Void)?

    func refresh() async {
        installed = await OllamaClient.shared.listModels()
    }

    /// The writing model, or nil for "None" (spell check only, no AI rewrites or commands).
    var writingModel: String? {
        let m = Settings.shared.model
        return m.isEmpty ? nil : m
    }

    /// The model that cleans up dictation, or nil when cleanup shouldn't use a model.
    var cleanupModel: String? {
        Self.resolveCleanup(choice: DictationStore.shared.data.cleanupModel, writing: Settings.shared.model)
    }

    /// `choice` is "" for "same as writing model", `DictationData.noModel` for none, else a model name.
    nonisolated static func resolveCleanup(choice: String, writing: String) -> String? {
        switch choice {
        case DictationData.noModel: return nil
        case "": return writing.isEmpty ? nil : writing
        default: return choice
        }
    }

    var inUse: Set<String> { Set([writingModel, cleanupModel].compactMap { $0 }) }

    func setWritingModel(_ name: String) {
        let old = writingModel
        guard name != Settings.shared.model else { return }
        let oldCleanup = cleanupModel
        Settings.shared.model = name
        Log.llm.notice("writing model → \(name.isEmpty ? "none" : name, privacy: .public)")
        release([old, oldCleanup])
        onWritingModelChange?()
    }

    func setCleanupModel(_ choice: String) {
        let store = DictationStore.shared
        guard choice != store.data.cleanupModel else { return }
        let old = cleanupModel
        store.data.cleanupModel = choice
        Log.llm.notice("cleanup model → \(choice.isEmpty ? "same as writing" : choice, privacy: .public)")
        release([old])
    }

    /// Stops Ollama serving models Quill no longer uses. Only models that are actually loaded are
    /// unloaded, so switching never loads a model just to drop it.
    private func release(_ models: [String?]) {
        let stale = Set(models.compactMap { $0 }).subtracting(inUse)
        guard !stale.isEmpty else { return }
        Task {
            let loaded = await OllamaClient.shared.loadedModels()
            for m in stale where loaded.contains(m) { OllamaClient.shared.unload(model: m) }
        }
    }

    /// Frees every model Quill uses (memory pressure, pause).
    func unloadAll() {
        for m in inUse { OllamaClient.shared.unload(model: m) }
    }
}

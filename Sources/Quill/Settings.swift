import Foundation

/// User preferences, persisted in UserDefaults.
final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    /// Apps where Quill never runs: terminals, IDEs and code editors, password managers.
    static let defaultExcluded: [String] = [
        // Terminals
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
        // IDEs / code editors
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.exafunction.windsurf", "dev.zed.Zed", "dev.zed.Zed-Preview", "com.sublimetext.4",
        "com.sublimetext.3", "com.panic.Nova", "com.barebones.bbedit", "com.google.android.studio",
        "com.google.antigravity", "com.google.antigravity-ide", "com.vscodium", "com.apple.ScriptEditor2",
        // Credentials
        "com.1password.1password", "com.apple.keychainaccess", "com.apple.Passwords",
    ]
    /// Bundle-id prefixes excluded wholesale (every JetBrains IDE).
    static let excludedPrefixes = ["com.jetbrains."]

    var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }

    /// Writing model; "" means none (spell check only).
    var model: String {
        get { d.string(forKey: "model") ?? "qwen3.5:9b" }
        set { d.set(newValue, forKey: "model") }
    }

    var ollamaURL: URL {
        URL(string: d.string(forKey: "ollamaURL") ?? "http://127.0.0.1:11434")!
    }

    /// Show blue (clarity / style / rewrite) suggestions in addition to red errors.
    var showSuggestions: Bool {
        get { d.object(forKey: "showSuggestions") as? Bool ?? true }
        set { d.set(newValue, forKey: "showSuggestions") }
    }

    /// Extra apps the user paused Quill in from the menu.
    var userExcluded: Set<String> {
        get { Set(d.stringArray(forKey: "userExcluded") ?? []) }
        set { d.set(Array(newValue), forKey: "userExcluded") }
    }

    func isExcluded(_ bundleID: String?) -> Bool {
        guard let id = bundleID else { return true }
        if id == Bundle.main.bundleIdentifier { return true }
        if Self.defaultExcluded.contains(id) || userExcluded.contains(id) { return true }
        return Self.excludedPrefixes.contains { id.hasPrefix($0) }
    }
}

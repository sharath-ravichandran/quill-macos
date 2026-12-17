import os

/// Diagnostics, readable with:
///   log show --last 30m --predicate 'subsystem == "com.local.quill"' --info
enum Log {
    static let ax = Logger(subsystem: "com.local.quill", category: "ax")
    static let llm = Logger(subsystem: "com.local.quill", category: "llm")
    static let system = Logger(subsystem: "com.local.quill", category: "system")
    static let dictation = Logger(subsystem: "com.local.quill", category: "dictation")
}

import Foundation

enum IssueKind {
    /// Spelling, grammar, punctuation — drawn with a red underline.
    case error
    /// Clarity, conciseness, tone, fluency, rewrites — drawn with a blue underline.
    case suggestion
}

enum IssueSource { case spelling, model }

/// An issue positioned relative to the start of the sentence it was found in.
struct RelativeIssue: Hashable {
    var range: NSRange
    var original: String
    var replacement: String
    var kind: IssueKind
    var message: String
    var source: IssueSource
}

/// An issue positioned in the full text of the focused field (UTF-16 offsets, as AX uses).
struct Issue: Identifiable, Hashable {
    var range: NSRange
    var original: String
    var replacement: String
    var kind: IssueKind
    var message: String
    var source: IssueSource

    var title: String {
        switch (kind, source) {
        case (.error, .spelling): return "Spelling"
        case (.error, .model): return "Correctness"
        case (.suggestion, _): return "Clarity"
        }
    }

    /// Stable across re-merges so a hovered card survives the analyzer recomputing.
    var id: String { "\(range.location):\(range.length):\(original)\u{1}\(replacement)" }
}

extension NSRange {
    var end: Int { location + length }
    func overlaps(_ o: NSRange) -> Bool { location < o.end && o.location < end }
}

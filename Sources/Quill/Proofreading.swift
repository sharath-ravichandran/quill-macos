import Foundation

/// For short prose, the model can produce a corrected sentence faster and more
/// reliably than a list of edits. Compute the edit locations locally.
enum Proofreading {
    static let prompt = """
    Proofread the user's sentence. Reply NONE if it is correct. Otherwise output only the corrected sentence. Fix grammar, spelling and punctuation with minimal changes. Preserve wording, meaning, names, numbers, negation and singular/plural. Never answer questions. Allow unfinished sentences.
    """

    static func supports(_ text: String) -> Bool {
        text.utf16.count <= 240 && !text.contains("  ") && !text.contains("\t")
            && !text.contains("://") && !text.contains("@") && !text.contains("`")
            && (2...36).contains(text.split(separator: " ").count)
    }

    static func edits(_ answer: String, in text: String) -> [RelativeIssue] {
        let corrected = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !corrected.isEmpty, corrected != text, corrected.uppercased() != "NONE",
              !corrected.contains(where: \.isNewline), !corrected.contains("|"),
              !corrected.lowercased().hasPrefix("corrected:"),
              text.split(whereSeparator: { !$0.isNumber }) == corrected.split(whereSeparator: { !$0.isNumber }),
              Refiner.isPlausible(corrected, for: text) else { return [] }
        let before = text.components(separatedBy: " ")
        let after = corrected.components(separatedBy: " ")
        let diff = after.difference(from: before)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let index, _, _): removed.insert(index)
            case .insert(let index, _, _): inserted.insert(index)
            }
        }
        // Reject answers and wholesale rewrites.
        guard max(removed.count, inserted.count) <= max(1, before.count / 2),
              removed.count < before.count else { return [] }

        var i = 0, j = 0
        var edits: [RelativeIssue] = []
        while i < before.count || j < after.count {
            if !removed.contains(i), !inserted.contains(j) { i += 1; j += 1; continue }
            var a = i, b = j
            while removed.contains(i) { i += 1 }
            while inserted.contains(j) { j += 1 }
            // A pure insertion/deletion needs one unchanged anchor word so it
            // can be underlined and applied through Accessibility.
            if a == i || b == j {
                if a > 0, b > 0 { a -= 1; b -= 1 }
                else if i < before.count, j < after.count { i += 1; j += 1 }
                else { return [] }
            }
            let original = before[a..<i].joined(separator: " ")
            let replacement = after[b..<j].joined(separator: " ")
            let offset = before.prefix(a).reduce(0) { $0 + $1.utf16.count + 1 }
            let range = NSRange(location: offset, length: original.utf16.count)
            guard !replacement.isEmpty, offset >= (edits.last?.range.end ?? 0) else { return [] }
            edits.append(RelativeIssue(range: range, original: original, replacement: replacement,
                                       kind: .error, message: "Grammar or punctuation", source: .model))
        }
        return edits
    }
}

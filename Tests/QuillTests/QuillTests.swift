import Foundation
import Testing
@testable import Quill

@Suite struct ParserTests {
    let sentence = "Me and him goes to the store, its really very big."

    @Test func parsesLinesIntoRangedIssues() {
        let out = """
        E|Me and him|He and I|Pronoun case
        E|goes|go|Agreement
        S|its|it's|Missing apostrophe
        S|really very big|huge|Redundant adverbs
        garbage line
        E|not in text|x|ignored
        """
        let issues = OllamaClient.parse(out, in: sentence)
        #expect(issues.map(\.original) == ["Me and him", "goes", "its", "really very big"])
        let ns = sentence as NSString
        for i in issues { #expect(ns.substring(with: i.range) == i.original) }
        // Apostrophe-only change is promoted to an error even though the model said S.
        #expect(issues[2].kind == .error)
        #expect(issues[3].kind == .suggestion)
    }

    @Test func dropsNoOpsAndNone() {
        #expect(OllamaClient.parse("NONE", in: sentence).isEmpty)
        #expect(OllamaClient.parse("E|goes|goes|same", in: sentence).isEmpty)
    }

    @Test func duplicateOriginalsMapToDistinctOccurrences() {
        let s = "the cat and the dog"
        let issues = OllamaClient.parse("E|the|The|Capitalize\nE|the|a|Article", in: s)
        #expect(issues.map(\.range.location) == [0, 12])
    }

    @Test func stripsThinkBlock() {
        #expect(OllamaClient.stripThinking("<think>hmm</think>E|a|b|c") == "E|a|b|c")
    }
}

@Suite struct TextTests {
    @Test func splitsSentencesAndLines() {
        let text = "Hello there. How are you?\n\nSecond paragraph here"
        let parts = Analyzer.splitSentences(text).map(\.text)
        #expect(parts == ["Hello there.", "How are you?", "Second paragraph here"])
        let ns = text as NSString
        for s in Analyzer.splitSentences(text) { #expect(ns.substring(with: s.range) == s.text) }
    }

    @Test func placeholderValuesCountAsEmpty() {
        #expect(FocusTracker.isPlaceholder("Type a message", labels: ["Type a message", nil]))
        #expect(FocusTracker.isPlaceholder(" type a message ", labels: [nil, "Type a message"]))
        #expect(!FocusTracker.isPlaceholder("Type a message to John", labels: ["Type a message"]))
        #expect(!FocusTracker.isPlaceholder("", labels: [""]))
    }

    @Test func remapShiftsAndDropsAcrossEdits() {
        let old = "aaa bbb ccc"
        func issue(_ loc: Int, _ len: Int) -> Quill.Issue {
            Quill.Issue(range: NSRange(location: loc, length: len), original: "", replacement: "",
                  kind: .error, message: "", source: .model)
        }
        let issues = [issue(0, 3), issue(4, 3), issue(8, 3)]
        // Insert "XX" inside "bbb": first unchanged, second dropped, third shifted by 2.
        let mapped = Analyzer.remap(issues, from: old, to: "aaa bXXbb ccc")
        #expect(mapped.map(\.range.location) == [0, 10])
    }
}

@Suite struct CorrectionTests {
    @Test func skipsPartialWords() {
        let issues = OllamaClient.parse("E|he|she|Pronoun", in: "the one he saw")
        #expect(issues.map(\.range.location) == [8])
    }

    @Test func staleCardCannotPickAnArbitraryOccurrence() {
        #expect(TextReplacer.locate("go", near: NSRange(location: 3, length: 2), in: "go and go") == nil)
        #expect(TextReplacer.locate("go", near: NSRange(location: 500, length: 2), in: "go") == nil)
    }

    @MainActor @Test func acceptedEditsTrackTextUntilEdited() {
        let analyzer = Analyzer()
        defer { analyzer.reset() }
        func update(_ text: String) {
            analyzer.update(text: text, selection: nil, visibleRange: nil)
        }
        update("He go and I stays.")
        for (offset, word, fix) in [(12, "stays", "stay"), (3, "go", "goes")] {
            analyzer.remove(Quill.Issue(range: NSRange(location: offset, length: word.count),
                original: word, replacement: fix, kind: .error, message: "", source: .model), ignore: false)
        }
        update("He goes and I stay.")
        #expect(analyzer.accepted.map(\.range.location) == [14, 3])
        update("🙂 He goes and I stay.")
        #expect(analyzer.accepted.map(\.range.location) == [17, 6])
        update("🙂 He went and I stay.")
        #expect(analyzer.accepted.map(\.range.location) == [17])
    }
}

@Suite struct BrowserAndCleanupTests {
    @Test func webTextNodeRangesPreserveUTF16Offsets() {
        let field = "🙂 She go to work. She go to work." as NSString
        #expect(FocusTracker.matchRun("She\u{a0}go", in: field, from: 0) == NSRange(location: 3, length: 6))
        #expect(FocusTracker.matchRun("She go", in: field, from: 9)?.location == 19)
        #expect(FocusTracker.matchRun("absent", in: field, from: 0) == nil)
    }

    @Test func lightPromptRespectsWorkProfile() {
        var data = DictationData()
        data.dictionary = ["Quill"]
        data.styles[.work] = .formal
        let ctx = DictationContext(appName: "Brave", category: .work, textBefore: "")
        func prompt(_ s: String) -> String { Refiner.cleanupPrompt(context: ctx, data: data, transcript: s) }
        let basic = prompt("Can we meet today?")
        #expect(basic.contains("Quill"))
        #expect(basic.contains("complete punctuation"))
        #expect(prompt("Tuesday actually Wednesday").contains("final choice"))
        #expect(prompt("first milk second bread third tea").contains("numbered list"))
        #expect(prompt("Hello new paragraph thanks").contains("Spoken commands"))
        #expect(basic.count < prompt("").count / 2)
    }
}

@Suite struct LocalEditTests {
    @Test func convertsProofreadTextToIndependentEdits() {
        for (input, output) in [
            ("She go to work yesterday.", "She went to work yesterday."),
            ("🙂 We discuss about it and she agree.", "🙂 We discuss it and she agrees."),
            ("This is the the most important part.", "This is the most important part."),
            ("She going home.", "She is going home."),
            ("The The report arrived.", "The report arrived.")
        ] {
            let mutable = NSMutableString(string: input)
            for edit in Proofreading.edits(output, in: input).reversed() {
                #expect(mutable.substring(with: edit.range) == edit.original)
                mutable.replaceCharacters(in: edit.range, with: edit.replacement)
            }
            #expect(mutable as String == output)
        }
    }

    @Test func rejectsAnswersAndMeaningChanges() {
        #expect(Proofreading.edits("NONE", in: "Looks good.").isEmpty)
        #expect(Proofreading.edits("Send 41 reports.", in: "Send 14 reports.").isEmpty)
        #expect(Proofreading.edits("Approve it.", in: "Do not approve it.").isEmpty)
        #expect(Proofreading.edits("It is Paris.", in: "What is the capital of France?").isEmpty)
    }
}

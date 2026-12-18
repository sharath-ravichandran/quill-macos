import AppKit
import Foundation
import Testing
@testable import Quill

@Suite struct DictationTests {
    @Test func rejectsLostAmountNegation() {
        let spoken = "The total is four hundred and twenty five dollars not five hundred."
        #expect(!Refiner.isPlausible("The total is $500.", for: spoken))
        #expect(Refiner.isPlausible("The total is $425, not $500.", for: spoken))
    }

    @Test func snippetsAreProtectedAndRestored() {
        let snippets = [Snippet(trigger: "my calendar link", expansion: "https://cal.com/me"),
                        Snippet(trigger: "my calendar", expansion: "WRONG")]
        let (p, tokens) = Refiner.protectSnippets("Here is My Calendar Link, thanks", snippets)
        #expect(p == "Here is ⟦1⟧, thanks")  // longest trigger wins, case-insensitive
        #expect(Refiner.restoreSnippets(p, tokens) == "Here is https://cal.com/me, thanks")
    }

    @Test func snippetNotTriggeredInsideWords() {
        let (p, tokens) = Refiner.protectSnippets("I can't go", [Snippet(trigger: "can", expansion: "X")])
        #expect(tokens.isEmpty && p == "I can't go")
    }

    @Test func droppedSnippetTokenIsAppended() {
        #expect(Refiner.restoreSnippets("Thanks.", ["⟦1⟧": "Sig"]) == "Thanks.\nSig")
    }

    @Test func replacementsMatchWholeWordsCaseInsensitively() {
        let r = [Replacement(from: "cuber needs", to: "Kubernetes"), Replacement(from: "quil", to: "Quill")]
        #expect(Refiner.applyReplacements("Deploy Cuber needs with quil and quilt", r) == "Deploy Kubernetes with Quill and quilt")
    }

    @Test func fitsToCursorWithSpacing() {
        #expect(DictationController.fitToCursor("world", before: "hello") == " world")
        #expect(DictationController.fitToCursor("world", before: "hello ") == "world")
        #expect(DictationController.fitToCursor(", and more", before: "hello") == ", and more")
        #expect(DictationController.fitToCursor("Hi", before: "") == "Hi")
    }

    @Test func cleanupModelResolution() {
        #expect(ModelCatalog.resolveCleanup(choice: "", writing: "qwen3.5:9b") == "qwen3.5:9b")
        #expect(ModelCatalog.resolveCleanup(choice: "", writing: "") == nil)
        #expect(ModelCatalog.resolveCleanup(choice: DictationData.noModel, writing: "qwen3.5:9b") == nil)
        #expect(ModelCatalog.resolveCleanup(choice: "qwen3.5:4b", writing: "") == "qwen3.5:4b")
    }

    @Test func refineWithoutModelSkipsCleanup() async {
        var data = DictationData()
        data.cleanup = .light
        data.replacements = [Replacement(from: "quil", to: "Quill")]
        let ctx = DictationContext(appName: "Notes", category: .other, textBefore: "")
        let out = await Refiner.refine("um so quil is great", context: ctx, data: data, model: nil, fallbackModel: "")
        #expect(out == "um so Quill is great")
    }

    @Test func detectsSearchCommands() {
        #expect(Refiner.searchQuery(in: "Search for best ramen in Bangalore.") == "best ramen in bangalore")
        #expect(Refiner.searchQuery(in: "make this shorter") == nil)
    }

    @Test func filtersWhisperHallucinations() {
        #expect(DictationController.isHallucination(" Thank you."))
        #expect(!DictationController.isHallucination("Thank you for the update"))
    }

    @Test func plausibilityRejectsAnswers() {
        #expect(Refiner.isPlausible("What's the capital of France?", for: "whats the capital of france"))
        #expect(!Refiner.isPlausible(String(repeating: "Paris is the capital. ", count: 20), for: "whats the capital of france"))
        #expect(!Refiner.isPlausible("The capital of France is Paris.", for: "What is the capital of France?"))
    }

    @Test func stripsInventedAmPm() {
        #expect(Refiner.removeInventedMeridiem("Meet at 3:00 PM and 4:30 pm.", spoken: "meet at three and four thirty") == "Meet at 3 and 4:30.")
        #expect(Refiner.removeInventedMeridiem("Meet at 3 PM.", spoken: "meet at three pm") == "Meet at 3 PM.")
        #expect(Refiner.removeInventedMeridiem("Spam me", spoken: "spam me") == "Spam me")
    }

    @Test func numbersMustComeFromTheSpeaker() {
        let spoken = "my number is nine eight four five zero and the code is 2024"
        #expect(Refiner.numbersPreserved("My number is 98450 and the code is 2024.", spoken: spoken))
        #expect(Refiner.numbersPreserved("My number is 984-50.", spoken: spoken))
        #expect(!Refiner.numbersPreserved("My number is 984560.", spoken: spoken))   // invented digit
        #expect(!Refiner.numbersPreserved("The code is 2025.", spoken: spoken))
        #expect(Refiner.numbersPreserved("Meet at 3 on May 12.", spoken: "meet at three on may twelfth"))  // short numbers aren't checked
    }

    @Test func wavHeaderIsValid() {
        let d = AudioRecorder.wav([0, 0.5, -0.5])
        #expect(d.count == 44 + 6)
        #expect(String(data: d.prefix(4), encoding: .ascii) == "RIFF")
    }

    @Test func dictionaryTermsOnlyReplaceSoundAlikes() {
        let dict = ["Kubernetes", "Sharath", "Quill"]
        #expect(Refiner.vocabularyRespected("Deploy it to Kubernetes.", spoken: "deploy it to cooper netties", dictionary: dict))
        #expect(Refiner.vocabularyRespected("Thanks, Sharath.", spoken: "thanks sharat", dictionary: dict))
        #expect(Refiner.vocabularyRespected("Open Quill.", spoken: "open quill", dictionary: dict))
        #expect(!Refiner.vocabularyRespected("Deploy it to Kubernetes.", spoken: "deploy it to production", dictionary: dict))
        #expect(!Refiner.vocabularyRespected("Quill world.", spoken: "hello world", dictionary: dict))
        #expect(!Refiner.vocabularyRespected("Sharath, Quill, Kubernetes.", spoken: "see you tomorrow", dictionary: dict))
    }

    @Test func whisperPromptEchoIsDetected() {
        let vocab = ["Kubernetes", "Sharath", "Quill", "Ollama"]
        #expect(WhisperTranscriber.echoesPrompt("Vocabulary: Kubernetes, Sharath.", vocabulary: vocab))
        #expect(WhisperTranscriber.echoesPrompt("Kubernetes, Sharath, Quill, Ollama.", vocabulary: vocab))
        #expect(!WhisperTranscriber.echoesPrompt("Deploy Quill to Kubernetes tomorrow morning please.", vocabulary: vocab))
        #expect(!WhisperTranscriber.echoesPrompt("Kubernetes", vocabulary: vocab))
    }

    @Test func continuesSentenceAfterCursorText() {
        #expect(Refiner.continueSentence("We should go.", after: "I think ", dictionary: []) == "we should go.")
        #expect(Refiner.continueSentence("Can you also fix this?", after: "Sure, thanks.", dictionary: []) == "Can you also fix this?")
        #expect(Refiner.continueSentence("Thanks.", after: "Hi Sam,\n", dictionary: []) == "Thanks.")
        #expect(Refiner.continueSentence("Thanks.", after: "", dictionary: []) == "Thanks.")
        #expect(Refiner.continueSentence("I agree.", after: "and ", dictionary: []) == "I agree.")
        #expect(Refiner.continueSentence("AGL is in.", after: "and ", dictionary: []) == "AGL is in.")
        #expect(Refiner.continueSentence("Pitchbook data.", after: "using ", dictionary: ["Pitchbook"]) == "Pitchbook data.")
    }
}

@Suite struct AudioWindowTests {
    @Test func shortEnglishClipsOnly() {
        let turbo = "ggml-large-v3-turbo-q5_0.bin"
        #expect(WhisperTranscriber.audioContext(samples: 128000, model: turbo, language: "en") == 750)
        #expect(WhisperTranscriber.audioContext(samples: 128001, model: turbo, language: "en") == 0)
        #expect(WhisperTranscriber.audioContext(samples: 32000, model: turbo, language: "auto") == 0)
        #expect(WhisperTranscriber.audioContext(samples: 32000, model: "other", language: "en") == 0)
    }
}

@Suite struct RefinementSafetyTests {
    @Test func rejectsDroppedContextAndReversedInstructions() {
        #expect(!Refiner.isPlausible("Wednesday at 3 to discuss the report.",
            for: "Um I was thinking we should meet on Tuesday actually Wednesday at 3 to discuss the report."))
        #expect(!Refiner.isPlausible("Approve invoice 98450.", for: "Don't approve invoice 98450."))
        #expect(Refiner.isPlausible("Don't approve it.", for: "Do not approve it."))
        #expect(Refiner.isPlausible("Wednesday.", for: "Tuesday no wait Wednesday."))
    }
}

@Suite struct PasteVerificationTests {
    private func snapshot(_ text: String, _ caret: Int?, _ count: Int?) -> PasteSnapshot {
        PasteSnapshot(text: text, selection: caret.map { NSRange(location: $0, length: 0) },
                      characterCount: count)
    }

    @Test func detectsEditorChangesEvenWithStaleAccessibilityText() {
        let before = snapshot("", 0, 0)
        #expect(before.changed(to: snapshot("", 8, 0)))
        #expect(before.changed(to: snapshot("", 0, 8)))
        #expect(before.changed(to: snapshot("inserted", nil, nil)))
        #expect(!before.changed(to: snapshot("", nil, nil)))
        #expect(!before.changed(to: before))
    }

    @Test func existingOccurrenceDoesNotProveInsertion() {
        let before = snapshot("already there", 13, 13)
        #expect(!before.changed(to: snapshot("already there", 13, 13)))
        #expect(before.changed(to: snapshot("already there again", 19, 19)))
    }
}

@Suite struct LightCleanupVoiceTests {
    @Test func preservesAcknowledgmentsAndSlang() {
        let spoken = "Yeah, please do that."
        #expect(!Refiner.preservesExpressions("Please do that.", spoken: spoken))
        #expect(!Refiner.preservesExpressions("Yes, please do that.", spoken: spoken))
        #expect(Refiner.preservesExpressions("Yeah, please do that.", spoken: "yeah please do that"))
        #expect(Refiner.preservesExpressions("Yo, can you check this?", spoken: "yo um can you check this"))
        #expect(!Refiner.preservesExpressions("You can do it.", spoken: "Yo you can do it."))
        #expect(!Refiner.preservesExpressions("Yeah.", spoken: "Yeah, yeah."))
        #expect(Refiner.preservesExpressions("Y’all, let's go.", spoken: "y'all uh let's go"))
        #expect(!Refiner.preservesExpressions("Let's go, dude.", spoken: "Dude, let's go, bro."))
    }

    @Test func bothPromptPathsKeepSpokenTone() {
        var data = DictationData()
        for category in [AppCategory.work, .code, .personal, .email] {
            data.styles[category] = .formal
            let context = DictationContext(appName: "Test", category: category, textBefore: "")
            let prompt = Refiner.cleanupPrompt(context: context, data: data, transcript: "yeah please do that")
            #expect(prompt.contains("Keep slang"))
            #expect(!prompt.contains("No greeting or sign-off"))
        }
    }
}

@Suite struct CleanupWrapperTests {
    @Test func stripsOnlyAddedPreambles() {
        let result = "Sure, here is the corrected text:\n\n\"Yo, can you check this?\""
        #expect(Refiner.unwrapCleanup(result, spoken: "Yo, um, can you check this?") == "Yo, can you check this?")
        #expect(Refiner.unwrapCleanup(result, spoken: result) == result)
    }
}

@Suite struct DictationPasteTests {
    @Test @MainActor func readWithStaleAccessibilityValue() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let delivery = DictationPaste("Hello 👋")
        #expect(delivery.write(to: board))
        let count = board.changeCount
        #expect(delivery.needsFallback(fieldChanged: false))
        #expect(!delivery.needsFallback(fieldChanged: true))
        #expect(board.string(forType: .string) == "Hello 👋")
        #expect(board.changeCount == count)
        #expect(!delivery.needsFallback(fieldChanged: false))
    }
}

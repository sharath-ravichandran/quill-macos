# Quill for macOS

Quill is a menu-bar writing assistant with inline suggestions, rewrites and [voice dictation](#voice-dictation).
In supported text fields, **red** underlines mark spelling and grammar errors. **Blue** underlines
suggest improvements to clarity, tone and word choice.

Hover (or click) an underline to see the fix and accept it with one click. The badge in the
bottom-right of the field shows the issue count; click it for the full list, **Fix all errors /
Accept all**, and whole-text or selection **rewrites** (Improve, Formal, Friendly, Concise, Fix only).

With local models, writing checks and transcription run on your Mac. The “Search for …” voice command opens a web search.

Inline checks skip terminals and code editors (Terminal, iTerm, Warp, Ghostty, Xcode,
VS Code, Cursor, Zed, JetBrains IDEs, Antigravity, …), password fields, search boxes and address bars.
You can also turn it off for any app from the menu-bar icon → **Disable in <App>**.

## Prerequisites

| Feature | What you need |
|---|---|
| Packaged app | Apple Silicon Mac running macOS 14 Sonoma or later. See [INSTALL.txt](INSTALL.txt) for DMG instructions. |
| Build from source | Swift 6 or later and the macOS 26 SDK or later (e.g. Xcode 26). The SDK provides SpeechAnalyzer even though the app targets macOS 14. |
| Inline spell check | Accessibility permission and the built-in macOS spell checker |
| Grammar, clarity, rewrites and voice commands | [Ollama](https://ollama.com) running locally with a writing model |
| Dictation | Microphone access and either Whisper with a speech model or Apple transcription on macOS 26 or later |
| AI cleanup of dictation | An Ollama model. By default Quill reuses the writing model. |

## Build and launch

From the repository root, check the active tools and build the app.

```bash
swift --version
xcrun --sdk macosx --show-sdk-version
scripts/build_app.sh
open build/Quill.app
```

To install instead, run `scripts/build_app.sh --install`. This quits Quill, replaces
`/Applications/Quill.app` and launches the new build. For a stable signing identity across
rebuilds, optionally run `scripts/create_signing_cert.sh` once before building.

1. Enable **Quill** in **System Settings → Privacy & Security → Accessibility**.
2. Open Quill from the menu bar. For spell check alone, set **Writing Model** and **Dictation Cleanup Model** to **None**.
3. In Notes, type a misspelled word and a space. Hover over the red underline to review the correction.

## Models

For AI suggestions, install and start Ollama, then download the default writing model.

```bash
ollama pull qwen3.5:9b
ollama list
```

Select the downloaded model under **Writing Model** in the Quill menu. Leave **Dictation Cleanup Model**
on **Same as Writing Model** to reuse it. If the list is empty, check that Ollama is running
at the default address `http://127.0.0.1:11434`.

Measured on an M3 Pro (18 GB):

| Model | Time per sentence | Quality |
|---|---|---|
| `qwen3.5:9b` (default) | 1–4 s | Excellent: catches pronoun case, agreement, homophones, wordiness, passive voice |
| `qwen3.5:4b` | 1–5 s | Noticeably worse: misclassifies issues, suggests no-op or wrong fixes |

Switch models from the menu-bar icon → **Writing Model** / **Dictation Cleanup Model**, or in
Hub → Settings. Both list whatever is installed in Ollama (`ollama pull <model>` and it appears).
Switching unloads the previous model from Ollama unless the other role still uses it. Choosing
**None** turns the AI off for that role: no writing model means spell check only (rewrites, Command
Mode and Transforms are unavailable), and no cleanup model means dictation is pasted as transcribed,
with only snippets and replacements applied. Results are cached per sentence, so only the
sentence you're editing gets re-checked. macOS's built-in spell checker underlines typos instantly
while the model runs.

## How it works

```
FocusTracker ──(focused AX text element + text, polled every 250 ms)──▶ Analyzer
   │                                                                     │ NSSpellChecker (instant)
   │                                                                     │ Ollama per sentence (debounced 0.6 s, cached)
   ▼                                                                     ▼
OverlayController ◀──────────────────────── issues (UTF-16 ranges) ──────┘
   │  AXBoundsForRange → screen rects → click-through overlay window draws underlines
   ▼
Hover/click → SuggestionCard (non-activating panel) → TextReplacer
                                                      (AX set-selected-text, ⌘V paste fallback)
```

| File | Role |
|---|---|
| `FocusTracker.swift` | Finds the focused editable element; skips excluded apps, secure, search and address fields; turns on Chromium/Electron accessibility |
| `Analyzer.swift` | Splits text into sentences, merges spelling and model results, carries underlines across edits |
| `OllamaClient.swift` | Prompt, compact `TYPE\|original\|replacement\|reason` output format (~4× fewer tokens than JSON), parser, rewrites |
| `Overlay.swift` | Underline overlay window and the corner badge |
| `Panels.swift` | Suggestion card and assistant panel (SwiftUI in non-activating panels, so focus never leaves your app) |
| `TextReplacer.swift` | Writes fixes back into the other app |
| `Settings.swift` | Model, exclusions, toggles |

Run the tests with `swift test`.

## Performance & safety

- **Accessibility work happens on a background thread.** Each poll reads only cheap attributes (focused element, character count, selection) with a 0.25 s timeout. The full text is fetched only when those change. Polling backs off for apps that answer slowly, and pauses for 60 s in an app that keeps answering slowly.
- **Models load on demand.** `qwen3.5:9b` runs with a 4k context (~1.4 GB, versus ~6 GB at Ollama's default 16k). It isn't loaded at launch and unloads after 10 idle minutes. Whisper starts on your first dictation and stops after 10 idle minutes.
- **Memory pressure:** on critical pressure, or a warning that lasts over 60 s while free memory is below 15%, Quill unloads every model and keeps only the instant spell checker (the badge shows ‖) until pressure clears. It then reloads the model and checks the sentences that were waiting. Brief warnings, which are routine on a busy Mac, are ignored so they don't cause cold starts. So is the warning that loading the model itself causes on a 16–18 GB Mac (free memory drops to ~25–30%); otherwise Quill would unload its own model every minute.
- **⌃⌥⌘P pauses everything** (underlines, dictation, models), and the same keys resume. This is also in the menu.
- **Diagnostics:** `log show --last 30m --predicate 'subsystem == "com.local.quill"' --info`

Don't run Grammarly Desktop or Wispr Flow alongside Quill. All three read the same text fields through Accessibility and share the same hotkeys.

## Known limitations

- Underlines need the app to report character positions over Accessibility (`AXBoundsForRange`).
  Native Cocoa apps, Safari and Chromium do. Apps that don't (some Electron editors, canvas-based
  editors) that expose text can still show the badge and the full suggestion list; only the inline
  underlines are missing.
- Google Docs draws text on a canvas, so it exposes no text at all.
- With ad-hoc signing (no `create_signing_cert.sh`), macOS may ask for Accessibility again after a rebuild.

## Voice dictation

Hold **fn** (🌐), speak, and release. Quill transcribes your speech locally, cleans it up with the
local LLM, and pastes it into whatever app has focus, including terminals and IDEs.

| Feature | How |
|---|---|
| Push-to-talk | Hold fn, release to paste |
| Hands-free | Double-tap fn; tap again (or ■ in the Flow Bar) to finish. Up to 20 min |
| Cancel | Esc, or ✕ in the Flow Bar |
| **Command Mode** | Hold fn + ⌃ and say an instruction ("make this more concise", "turn this into bullet points", "translate to Spanish", "draft a polite reply…"). Applies to the selection, or to the whole field. "Search for …" opens a web search |
| **Transforms** | ⌥1 Polish, ⌥2 Prompt Engineer, plus your own (⌥3–⌥9), on the selection or the whole field |
| **Auto Cleanup** | None / Light (removes fillers, fixes grammar, keeps your words) / Medium (also rephrases for clarity) |
| **Backtrack** | "Let's meet at 2 actually 3" becomes "Let's meet at 3." |
| **Smart Formatting** | Spoken lists become numbered lists; "new line", "new paragraph", "comma", "question mark"; times, emails, URLs, % |
| **Styles** | Formal / Casual / very casual / Excited!, chosen per app category: Personal, Work, Email, Code, Other. Detected from the app, or from the window title in browsers (Gmail, Slack…). Email gets greeting and sign-off layout; Code keeps identifiers (`user_id`) |
| **Dictionary** | Your words bias Whisper and the LLM; replacements fix things it keeps mishearing |
| **Snippets** | Say "my calendar link" and the saved text is inserted |
| **Hub** | Menu bar → Open Quill Hub… (⌘,): history (edited and original text), stats, and all the settings above |

### Set up dictation

1. Open **Quill Hub → Settings → Speech recognition** and choose an engine.
   - **Whisper** works on all supported macOS versions. Install [Homebrew](https://brew.sh)
     and run `brew install whisper-cpp`. In the Hub, download and select **Large v3 Turbo**.
     Quill looks for `whisper-server` in `/opt/homebrew/bin` or `/usr/local/bin`.
   - **Apple** requires macOS 26 or later. Quill also tries Apple transcription if Whisper is unavailable or fails.
2. In **System Settings → Keyboard**, set **Press 🌐 key to** to **Do Nothing**, or choose a different dictation key in the Hub.
3. Hold **fn** in a text field and allow **Microphone** access when prompted. Speak and release to paste.

Quill restores the clipboard after pasting. Press ⌘Z in the target app to undo.

### Optional English cleanup with Spokenly

[Spokenly Cleanup 1](https://huggingface.co/spokenly/cleanup-1-gguf) is a dedicated
dictation formatter. Quill uses the exact Ollama tag below to select its prompt format.
These commands install the tested 639 MB Q8 model in Ollama.

```bash
(
  set -e
  cd "$(mktemp -d)"
  curl -fL https://huggingface.co/spokenly/cleanup-1-gguf/resolve/main/cleanup-1-q8_0.gguf -o cleanup.gguf
  echo '66509e0fe1578d2ac4b0773c79a6c83e8d6f218618dfe11e4532beacd999b6e8  cleanup.gguf' | shasum -a 256 -c -
  printf '%s\n' 'FROM ./cleanup.gguf' 'TEMPLATE """{{ .Prompt }}"""' 'PARAMETER temperature 0' > Modelfile
  ollama create quill-spokenly:1-q8 -f Modelfile
  rm cleanup.gguf Modelfile
)
```

Select **Dictation Cleanup Model → quill-spokenly:1-q8** and use **Light** cleanup.
Spokenly uses a fixed formal punctuation style. Per-app styles and custom instructions
do not apply to this model. Check names, amounts and negations before sending.
Choose **Same as Writing Model** to switch back.

Debug the pipeline without a microphone: `.build/debug/Quill --dictate-file speech.wav Slack Work`
(16 kHz mono 16-bit WAV).

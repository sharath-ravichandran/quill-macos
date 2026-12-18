import AppKit
import AVFoundation
import SwiftUI

/// The Quill Hub: history & stats, dictionary, snippets, style, transforms and settings.
@MainActor
final class HubWindowController {
    static let shared = HubWindowController()
    private var window: NSWindow?

    func show(tab: HubTab = .home) {
        HubState.shared.tab = tab
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Quill"
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: HubView())
            w.center()
            w.setFrameAutosaveName("QuillHub")
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

enum HubTab: String, CaseIterable, Identifiable {
    case home = "Home", dictionary = "Dictionary", snippets = "Snippets", style = "Style",
         transforms = "Transforms", settings = "Settings"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "house"
        case .dictionary: return "character.book.closed"
        case .snippets: return "text.badge.plus"
        case .style: return "paintbrush"
        case .transforms: return "wand.and.stars"
        case .settings: return "gearshape"
        }
    }
    var tint: Color {
        switch self {
        case .home: return .blue
        case .dictionary: return .orange
        case .snippets: return .green
        case .style: return .pink
        case .transforms: return .purple
        case .settings: return .gray
        }
    }
}

@MainActor
final class HubState: ObservableObject {
    static let shared = HubState()
    @Published var tab: HubTab = .home
}

struct HubView: View {
    @ObservedObject var state = HubState.shared
    @ObservedObject var store = DictationStore.shared

    var body: some View {
        NavigationSplitView {
            List(HubTab.allCases, selection: Binding(get: { state.tab }, set: { if let t = $0 { state.tab = t } })) { tab in
                HStack(spacing: 10) {
                    IconTile(symbol: tab.icon, tint: tab.tint, size: 24)
                    Text(tab.rawValue).font(.system(size: 13, weight: .medium))
                }
                .padding(.vertical, 3)
                .tag(tab)
            }
            .safeAreaInset(edge: .bottom) { SidebarStatus().padding(12) }
            .navigationSplitViewColumnWidth(min: 190, ideal: 200)
        } detail: {
            ScrollView {
                Group {
                    switch state.tab {
                    case .home: HomeTab()
                    case .dictionary: DictionaryTab()
                    case .snippets: SnippetsTab()
                    case .style: StyleTab()
                    case .transforms: TransformsTab()
                    case .settings: SettingsTab()
                    }
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(alignment: .top) {
                // A soft wash of the section's color behind the page header.
                LinearGradient(colors: [state.tab.tint.opacity(0.10), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 220)
                    .ignoresSafeArea()
            }
            .environment(\.hubTint, state.tab.tint)
            .toggleStyle(TrailingSwitch())
        }
        .environmentObject(store)
        .frame(minWidth: 780, minHeight: 540)
    }
}

/// Dictation on/off and the hold key, pinned to the bottom of the sidebar.
private struct SidebarStatus: View {
    @ObservedObject var store = DictationStore.shared

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(store.data.enabled ? Color.green : Color.secondary).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.data.enabled ? "Dictation on" : "Dictation off").font(.system(size: 12, weight: .semibold))
                Text("Hold \(store.data.key.rawValue)").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct HubTintKey: EnvironmentKey { static let defaultValue: Color = .accentColor }
extension EnvironmentValues {
    var hubTint: Color {
        get { self[HubTintKey.self] }
        set { self[HubTintKey.self] = newValue }
    }
}

// MARK: - Shared bits

/// Page header: the section's icon tile, a large title and a one-line description.
private struct SectionTitle: View {
    @ObservedObject private var state = HubState.shared
    let title: String
    let subtitle: String?
    init(_ title: String, _ subtitle: String? = nil) { self.title = title; self.subtitle = subtitle }
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            IconTile(symbol: state.tab.icon, tint: state.tab.tint, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 26, weight: .bold, design: .rounded))
                if let subtitle { Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .padding(.bottom, 10)
    }
}

/// A rounded, gradient-filled square holding an SF Symbol, like System Settings.
private struct IconTile: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 28
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(LinearGradient(colors: [tint.opacity(0.85), tint], startPoint: .top, endPoint: .bottom))
            .frame(width: size, height: size)
            .overlay(Image(systemName: symbol).font(.system(size: size * 0.48, weight: .semibold)).foregroundStyle(.white))
            .shadow(color: tint.opacity(0.25), radius: size * 0.08, y: size * 0.04)
    }
}

private struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
            .shadow(color: .black.opacity(0.05), radius: 6, y: 2)
    }
}

/// Padded, rounded input surfaces shared by every text field and editor in the Hub.
private extension View {
    func inputBox() -> some View {
        textFieldStyle(.plain)
            .font(.system(size: 13))
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
    }

    func editorBox(height: CGFloat) -> some View {
        font(.system(size: 13))
            .lineSpacing(2)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 6).padding(.vertical, 8)
            .frame(height: height)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
    }
}

/// Label on the left, switch on the right, as in System Settings.
private struct TrailingSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer()
            Toggle("", isOn: configuration.$isOn).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
    }
}

/// Small heading above a group of cards.
private struct GroupLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
            .padding(.top, 6)
    }
}

/// A keyboard key, e.g. ⌃ or fn.
private struct Keycap: View {
    let label: String
    init(_ label: String) { self.label = label }
    var body: some View {
        Text(label).font(.system(size: 12, weight: .semibold, design: .rounded))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.white.opacity(0.35)))
    }
}

/// `@State` needs the SwiftUI macro plugin, which the Command Line Tools don't ship; this
/// ObservableObject box works the same way with @StateObject.
final class Field<T>: ObservableObject {
    @Published var v: T
    init(_ v: T) { self.v = v }
}

private func copy(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

// MARK: - Home

private struct HomeTab: View {
    @EnvironmentObject var store: DictationStore

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            hero
            HStack(spacing: 12) {
                StatTile(symbol: "text.word.spacing", tint: .blue, value: store.totalWords.formatted(), label: "Words dictated")
                StatTile(symbol: "speedometer", tint: .orange, value: "\(store.averageWPM)", label: "Words per minute")
                StatTile(symbol: "waveform", tint: .green, value: "\(store.data.history.count)", label: "Dictations")
            }
            HStack {
                GroupLabel("Recent activity")
                Spacer()
                if !store.data.history.isEmpty {
                    Button("Clear history", role: .destructive) { store.data.history.removeAll() }
                        .buttonStyle(.borderless).font(.system(size: 12))
                }
            }
            if store.data.history.isEmpty {
                Card {
                    HStack(spacing: 12) {
                        Image(systemName: "waveform.badge.mic").font(.system(size: 26)).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("No dictations yet").font(.headline)
                            Text("Hold \(store.data.key.rawValue) anywhere and start talking.").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            ForEach(days, id: \.0) { day, entries in
                VStack(alignment: .leading, spacing: 8) {
                    Text(day).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    VStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { i, e in
                            if i > 0 { Divider().padding(.leading, 58) }
                            HistoryRow(entry: e)
                        }
                    }
                    .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
                    .shadow(color: .black.opacity(0.05), radius: 6, y: 2)
                }
            }
        }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Welcome back").font(.system(size: 28, weight: .bold, design: .rounded))
            Text("Talk anywhere you can type. Quill writes it the way you meant it.")
                .font(.system(size: 14)).opacity(0.9)
            HStack(spacing: 18) {
                shortcut([keyLabel], "hold to talk")
                shortcut([keyLabel, keyLabel], "double-tap for hands-free")
                shortcut([keyLabel, store.data.key == .rightControl ? "⌥" : "⌃"], "command mode")
            }
            .padding(.top, 4)
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack(alignment: .topTrailing) {
                LinearGradient(colors: [Color(red: 0.36, green: 0.42, blue: 0.98), Color(red: 0.58, green: 0.33, blue: 0.93)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "waveform").font(.system(size: 96, weight: .bold)).foregroundStyle(.white.opacity(0.12))
                    .padding(24)
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .shadow(color: Color.purple.opacity(0.25), radius: 14, y: 6)
    }

    private var keyLabel: String {
        switch store.data.key {
        case .fn: return "fn"
        case .rightOption: return "right ⌥"
        case .rightCommand: return "right ⌘"
        case .rightControl: return "right ⌃"
        }
    }

    private func shortcut(_ keys: [String], _ label: String) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) { ForEach(Array(keys.enumerated()), id: \.offset) { Keycap($0.element) } }
            Text(label).font(.system(size: 12, weight: .medium)).opacity(0.9)
        }
    }

    /// The last 100 entries grouped by day, newest first.
    private var days: [(String, [HistoryEntry])] {
        let cal = Calendar.current
        var out: [(String, [HistoryEntry])] = []
        for e in store.data.history.prefix(100) {
            let title = cal.isDateInToday(e.date) ? "Today"
                : cal.isDateInYesterday(e.date) ? "Yesterday"
                : e.date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
            if out.last?.0 == title { out[out.count - 1].1.append(e) } else { out.append((title, [e])) }
        }
        return out
    }
}

private struct StatTile: View {
    let symbol: String
    let tint: Color
    let value: String
    let label: String
    var body: some View {
        Card {
            IconTile(symbol: symbol, tint: tint, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(value).font(.system(size: 26, weight: .bold, design: .rounded)).monospacedDigit()
                Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
    }
}

/// One dictation: app avatar, app name and time, the text, and actions that appear on hover.
private struct HistoryRow: View {
    let entry: HistoryEntry
    @StateObject private var showRaw = Field(false)
    @StateObject private var hovering = Field(false)
    @StateObject private var copied = Field(false)

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            avatar
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.app).font(.system(size: 12, weight: .semibold))
                    Text(entry.date, format: .dateTime.hour().minute()).font(.system(size: 12)).foregroundStyle(.tertiary)
                    if entry.command {
                        Label("Command", systemImage: "wand.and.stars").font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.purple.opacity(0.15), in: Capsule()).foregroundStyle(.purple)
                    }
                    Spacer()
                    HStack(spacing: 10) {
                        Button(showRaw.v ? "Show edited" : (entry.command ? "Show instruction" : "Show original")) { showRaw.v.toggle() }
                        Button {
                            copy(showRaw.v ? entry.raw : entry.cleaned)
                            copied.v = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied.v = false }
                        } label: { Label(copied.v ? "Copied" : "Copy", systemImage: copied.v ? "checkmark" : "doc.on.doc") }
                    }
                    .buttonStyle(.borderless).font(.system(size: 12))
                    .opacity(hovering.v || showRaw.v || copied.v ? 1 : 0)
                }
                Text(showRaw.v ? entry.raw : entry.cleaned)
                    .font(.system(size: 13.5))
                    .foregroundStyle(showRaw.v ? .secondary : .primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(hovering.v ? Color.primary.opacity(0.03) : .clear)
        .contentShape(Rectangle())
        .onHover { hovering.v = $0 }
    }

    private var avatar: some View {
        let palette: [Color] = [.blue, .orange, .green, .pink, .purple, .teal, .indigo, .red]
        let tint = palette[abs(entry.app.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }) % palette.count]
        return Circle().fill(tint.gradient).frame(width: 30, height: 30)
            .overlay(Text(String(entry.app.prefix(1)).uppercased()).font(.system(size: 13, weight: .bold)).foregroundStyle(.white))
    }
}

// MARK: - Dictionary

private struct DictionaryTab: View {
    @EnvironmentObject var store: DictationStore
    @StateObject private var word = Field("")
    @StateObject private var from = Field("")
    @StateObject private var to = Field("")

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitle("Dictionary", "Names, jargon and acronyms Quill should always spell your way. They bias the speech recognizer and the cleanup model.")
            Card {
                HStack {
                    TextField("Add a word or name (e.g. Kubernetes, Priya, AGL)", text: $word.v).inputBox().onSubmit(addWord)
                    Button("Add", action: addWord).disabled(word.v.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                FlowLayout(spacing: 6) {
                    ForEach(store.data.dictionary, id: \.self) { w in
                        HStack(spacing: 4) {
                            Text(w)
                            Button { store.data.dictionary.removeAll { $0 == w } } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                        }
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.25)))
                    }
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                GroupLabel("Replacements")
                Text("When Quill keeps hearing something wrong, replace it automatically.").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Card {
                HStack {
                    TextField("Heard as (e.g. cuber needs)", text: $from.v).inputBox()
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    TextField("Write as (e.g. Kubernetes)", text: $to.v).inputBox().onSubmit(addReplacement)
                    Button("Add", action: addReplacement).disabled(from.v.isEmpty || to.v.isEmpty)
                }
                ForEach(store.data.replacements) { r in
                    HStack {
                        Text(r.from).foregroundStyle(.secondary)
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                        Text(r.to)
                        Spacer()
                        Button { store.data.replacements.removeAll { $0.id == r.id } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private func addWord() {
        let w = word.v.trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty, w.count <= 60, !store.data.dictionary.contains(w) else { return }
        store.data.dictionary.append(w)
        word.v = ""
    }

    private func addReplacement() {
        guard !from.v.isEmpty, !to.v.isEmpty else { return }
        store.data.replacements.append(Replacement(from: from.v, to: to.v))
        from.v = ""; to.v = ""
    }
}

/// Wrapping horizontal layout for word chips.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 { x = 0; y += row + spacing; row = 0 }
            x += size.width + spacing; row = max(row, size.height)
        }
        return CGSize(width: width, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + spacing; row = max(row, size.height)
        }
    }
}

// MARK: - Snippets

private struct SnippetsTab: View {
    @EnvironmentObject var store: DictationStore
    @StateObject private var trigger = Field("")
    @StateObject private var expansion = Field("")

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitle("Snippets", "Say a short trigger phrase and Quill inserts the full text: your calendar link, address, email signature…")
            Card {
                TextField("Trigger phrase (e.g. my calendar link)", text: $trigger.v).inputBox()
                TextEditor(text: $expansion.v).editorBox(height: 90)
                    .overlay(alignment: .topLeading) {
                        if expansion.v.isEmpty {
                            Text("Text to insert (e.g. https://cal.com/you)").font(.system(size: 13)).foregroundStyle(.tertiary)
                                .padding(.horizontal, 11).padding(.vertical, 8).allowsHitTesting(false)
                        }
                    }
                Button("Add snippet") {
                    store.data.snippets.append(Snippet(trigger: trigger.v.trimmingCharacters(in: .whitespaces), expansion: expansion.v))
                    trigger.v = ""; expansion.v = ""
                }
                .disabled(trigger.v.trimmingCharacters(in: .whitespaces).isEmpty || expansion.v.isEmpty)
            }
            ForEach(store.data.snippets) { s in
                Card {
                    HStack {
                        Text("“\(s.trigger)”").font(.headline)
                        Spacer()
                        Button { store.data.snippets.removeAll { $0.id == s.id } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                    }
                    Text(s.expansion).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
    }
}

// MARK: - Style

private struct StyleTab: View {
    @EnvironmentObject var store: DictationStore

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitle("Style", "Quill adapts how your dictation is written to the app you're in.")
            ForEach(AppCategory.allCases) { cat in
                Card {
                    Text(cat.rawValue).font(.headline)
                    Text(cat.examples).font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        ForEach(cat.styles) { style in
                            let selected = (store.data.styles[cat] ?? .casual) == style
                            Button { store.data.styles[cat] = style } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(style.rawValue).font(.system(size: 13, weight: .semibold))
                                    Text(style.blurb).font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(selected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.04),
                                            in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.5))
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            GroupLabel("Auto Cleanup")
            Card {
                Picker("", selection: $store.data.cleanup) {
                    ForEach(CleanupLevel.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                Text(store.data.cleanup.blurb).foregroundStyle(.secondary)
                Toggle("Smart formatting — lists, numbers, times, emails and URLs", isOn: $store.data.smartFormatting)
                Text("Backtrack is always on: say “actually”, “scratch that” or just restate, and Quill keeps only what you meant. Say “new line”, “new paragraph”, “comma”, “question mark”… for explicit formatting.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Transforms

private struct TransformsTab: View {
    @EnvironmentObject var store: DictationStore

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitle("Transforms", "Select text in any app (or just put the cursor in a field) and press the shortcut to rewrite it in place.")
            ForEach($store.data.transforms) { $t in
                Card {
                    HStack {
                        TextField("Name", text: $t.name).font(.headline).textFieldStyle(.plain)
                        Spacer()
                        Picker("Shortcut", selection: $t.slot) {
                            ForEach(1...9, id: \.self) { Text("⌥\($0)").tag($0) }
                        }.frame(width: 150)
                        Button { store.data.transforms.removeAll { $0.id == t.id } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                    }
                    TextEditor(text: $t.prompt).editorBox(height: 72)
                }
            }
            HStack {
                Button("Add transform") {
                    let used = Set(store.data.transforms.map(\.slot))
                    let slot = (1...9).first { !used.contains($0) } ?? 9
                    store.data.transforms.append(Transform(name: "Custom", prompt: "Rewrite this text to…", slot: slot))
                }
                Button("Reset to defaults") { store.data.transforms = DictationData.defaultTransforms }
            }
            Text("Command Mode: hold \(store.data.key.rawValue) + ⌃ and say what to do — “make this more concise”, “turn this into bullet points”, “translate to Spanish”, “draft a polite reply declining”, or “search for …”.")
                .foregroundStyle(.secondary)
        }
        .onChange(of: store.data.transforms) { DictationController.shared.applySettings() }
    }
}

// MARK: - Settings

private struct SettingsTab: View {
    @EnvironmentObject var store: DictationStore
    @ObservedObject private var catalog = ModelCatalog.shared
    @StateObject private var grammarModel = Field(Settings.shared.model)
    @StateObject private var grammarOn = Field(Settings.shared.enabled)
    @StateObject private var suggestionsOn = Field(Settings.shared.showSuggestions)
    @StateObject private var downloader = ModelDownloader()

    private let languages = [("en", "English"), ("auto", "Auto-detect (100+ languages)"), ("hi", "Hindi"), ("ta", "Tamil"),
                             ("es", "Spanish"), ("fr", "French"), ("de", "German"), ("pt", "Portuguese"), ("ja", "Japanese"), ("zh", "Chinese")]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitle("Settings")
            GroupLabel("Dictation")
            Card {
                Toggle("Enable voice dictation", isOn: $store.data.enabled)
                Picker("Dictation key", selection: $store.data.key) {
                    ForEach(DictationKey.allCases) { Text($0.rawValue).tag($0) }
                }
                if store.data.key == .fn, fnUsage != 0 {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text("Set System Settings → Keyboard → “Press 🌐 key to” → “Do Nothing”, or holding fn will also open the emoji picker / Apple dictation.")
                            .font(.caption)
                        Button("Open Keyboard Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
                        }
                    }
                }
                Picker("Language", selection: $store.data.language) {
                    ForEach(languages, id: \.0) { Text($0.1).tag($0.0) }
                }
                Picker("Cleanup model", selection: Binding(get: { store.data.cleanupModel },
                                                           set: { catalog.setCleanupModel($0) })) {
                    Text("Same as writing model").tag("")
                    Text("None (paste the raw transcript)").tag(DictationData.noModel)
                    modelOptions(selected: store.data.cleanupModel)
                }
                Picker("Microphone", selection: $store.data.microphone) {
                    ForEach(MicChoice.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Play start / stop sounds", isOn: $store.data.playSounds)
            }
            GroupLabel("Speech recognition")
            Card {
                Picker("Engine", selection: $store.data.engine) {
                    ForEach(STTEngine.allCases) { Text($0.rawValue).tag($0) }
                }
                if store.data.engine == .whisper {
                    if WhisperTranscriber.binary == nil {
                        Label("whisper.cpp isn't installed. Run `brew install whisper-cpp` — Quill uses Apple's recognizer until then.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    ForEach(ModelDownloader.catalog, id: \.file) { m in
                        HStack {
                            Image(systemName: store.data.whisperModel == m.file ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading) {
                                Text(m.name)
                                Text(m.note).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if downloader.downloading == m.file {
                                ProgressView(value: downloader.progress).frame(width: 120)
                            } else if FileManager.default.fileExists(atPath: WhisperTranscriber.modelURL(m.file).path) {
                                if store.data.whisperModel != m.file { Button("Use") { store.data.whisperModel = m.file } }
                            } else {
                                Button("Download") { downloader.download(m) }
                            }
                        }
                    }
                    if let err = downloader.error { Text(err).foregroundStyle(.red).font(.caption) }
                }
            }
            GroupLabel("Writing assistant (underlines)")
            Card {
                Toggle("Check writing as I type", isOn: $grammarOn.v)
                    .onChange(of: grammarOn.v) { Settings.shared.enabled = grammarOn.v }
                Toggle("Show clarity suggestions (blue)", isOn: $suggestionsOn.v)
                    .onChange(of: suggestionsOn.v) { Settings.shared.showSuggestions = suggestionsOn.v }
                Picker("Model (also used for Command Mode & Transforms)", selection: $grammarModel.v) {
                    Text("None (spell check only)").tag("")
                    modelOptions(selected: grammarModel.v, writing: true)
                }
                .onChange(of: grammarModel.v) { catalog.setWritingModel(grammarModel.v) }
                HStack {
                    Text(catalog.writingModels.isEmpty
                         ? "No Ollama models found. Start Ollama, or install one with `ollama pull qwen3.5:9b`."
                         : "Lists the models installed in Ollama. Switching unloads the previous model.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") { Task { await catalog.refresh() } }
                }
            }
            GroupLabel("Permissions")
            Card {
                permission("Accessibility", AX.isTrusted(prompt: false), "Privacy_Accessibility")
                permission("Microphone", AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "Privacy_Microphone")
            }
        }
        .task {
            await catalog.refresh()
            grammarModel.v = Settings.shared.model  // may have changed from the menu bar
        }
        .onChange(of: store.data.key) { DictationController.shared.applySettings() }
        .onChange(of: store.data.engine) { DictationController.shared.applySettings() }
        .onChange(of: store.data.whisperModel) { DictationController.shared.applySettings() }
        .onChange(of: store.data.enabled) { DictationController.shared.applySettings() }
    }

    /// Installed models, plus the selected one if it has since been removed from Ollama.
    @ViewBuilder private func modelOptions(selected: String, writing: Bool = false) -> some View {
        let available = writing ? catalog.writingModels : catalog.installed
        ForEach(available, id: \.self) { Text($0).tag($0) }
        if !selected.isEmpty, selected != DictationData.noModel, !available.contains(selected) {
            Text("\(selected) (not installed)").tag(selected)
        }
    }

    private var fnUsage: Int {
        UserDefaults(suiteName: "com.apple.HIToolbox")?.object(forKey: "AppleFnUsageType") as? Int ?? 2
    }

    private func permission(_ name: String, _ granted: Bool, _ anchor: String) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(granted ? .green : .red)
            Text(name)
            Spacer()
            if !granted {
                Button("Open Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
                }
            }
        }
    }
}

/// Downloads ggml Whisper models from Hugging Face into ~/Library/Application Support/Quill/models.
@MainActor
final class ModelDownloader: NSObject, ObservableObject, URLSessionDownloadDelegate {
    struct Model { let name: String; let file: String; let note: String }
    static let catalog = [
        Model(name: "Large v3 Turbo (recommended)", file: "ggml-large-v3-turbo-q5_0.bin", note: "547 MB · best accuracy, 100+ languages, ~1 s per utterance"),
        Model(name: "Small (English)", file: "ggml-small.en.bin", note: "466 MB · faster, English only"),
        Model(name: "Base (English)", file: "ggml-base.en.bin", note: "142 MB · fastest, least accurate"),
    ]

    @Published var downloading: String?
    @Published var progress: Double = 0
    @Published var error: String?

    func download(_ m: Model) {
        guard downloading == nil,
              let url = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(m.file)") else { return }
        downloading = m.file; progress = 0; error = nil
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        session.downloadTask(with: url).resume()
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let p = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0
        onMainThread { [self] in progress = p }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let name = downloadTask.originalRequest?.url?.lastPathComponent ?? "model.bin"
        let dest = WhisperTranscriber.modelURL(name)
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        let ok = (try? FileManager.default.moveItem(at: location, to: dest)) != nil
        onMainThread { [self] in
            downloading = nil
            if ok { DictationStore.shared.data.whisperModel = name } else { error = "Couldn't save the model." }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        onMainThread { [self] in
            downloading = nil
            self.error = "Download failed: \(error.localizedDescription)"
        }
    }
}

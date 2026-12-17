import AppKit
import SwiftUI

/// State shown in the Flow Bar.
@MainActor
final class FlowBarModel: ObservableObject {
    enum Phase: Equatable {
        case hidden
        case listening(command: Bool, handsFree: Bool)
        case working(String)
        case message(String)
        case result(String)   // Command Mode output with nowhere to paste
    }
    @Published var phase: Phase = .hidden
    @Published var levels: [Float] = Array(repeating: 0, count: 18)
    @Published var elapsed: TimeInterval = 0

    var onStop: () -> Void = {}
    var onCancel: () -> Void = {}

    func push(level: Float) {
        levels.removeFirst()
        levels.append(level)
    }
}

/// The pill at the bottom-centre of the screen (Wispr Flow's "Flow Bar").
@MainActor
final class FlowBar {
    let model = FlowBarModel()
    private let panel = FloatingPanel()
    private var hideWork: DispatchWorkItem?

    init() {
        panel.contentView = FirstMouseHostingView(rootView: FlowBarView(model: model))
    }

    func set(_ phase: FlowBarModel.Phase) {
        hideWork?.cancel()
        model.phase = phase
        if phase == .hidden { panel.orderOut(nil); return }
        if case .listening = phase { model.levels = Array(repeating: 0, count: model.levels.count); model.elapsed = 0 }
        layout()
        if case .message = phase {
            let w = DispatchWorkItem { [weak self] in onMainThread { self?.set(.hidden) } }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: w)
        }
    }

    private func layout() {
        guard let host = panel.contentView else { return }
        // Let SwiftUI settle the new phase before measuring.
        DispatchQueue.main.async { [weak self] in
            onMainThread {
                guard let self, self.model.phase != .hidden else { return }
                let size = host.fittingSize
                let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
                guard let vf = screen?.visibleFrame else { return }
                let origin = CGPoint(x: vf.midX - size.width / 2, y: vf.minY + 18)
                self.panel.setFrame(NSRect(origin: origin, size: size), display: true)
                self.panel.orderFrontRegardless()
            }
        }
    }
}

private struct FlowBarView: View {
    @ObservedObject var model: FlowBarModel
    private let accent = Color(nsColor: Palette.suggestion)
    private let commandColor = Color(red: 0.55, green: 0.36, blue: 0.96)

    var body: some View {
        content
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Color.black.opacity(0.86), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.12)))
            .foregroundStyle(.white)
            .padding(2)
            .fixedSize()
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .hidden:
            EmptyView()
        case let .listening(command, handsFree):
            HStack(spacing: 10) {
                if command {
                    Image(systemName: "wand.and.stars").foregroundStyle(commandColor)
                        .font(.system(size: 12, weight: .semibold))
                }
                waveform(color: command ? commandColor : .white)
                Text(timeString).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.6))
                if handsFree {
                    Button(action: model.onCancel) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                        .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7))
                    Button(action: model.onStop) {
                        Image(systemName: "stop.fill").font(.system(size: 9))
                            .frame(width: 20, height: 20).background(Color(nsColor: Palette.error), in: Circle())
                    }.buttonStyle(.plain)
                }
            }
        case .working(let label):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(.white)
                Text(label).font(.system(size: 12, weight: .medium))
            }
        case .message(let text):
            Text(text).font(.system(size: 12, weight: .medium))
        case .result(let text):
            VStack(alignment: .leading, spacing: 8) {
                ScrollView { Text(text).font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(width: 380).frame(maxHeight: 220)
                HStack {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        model.onCancel()
                    }
                    Button("Close", action: model.onCancel)
                }.buttonStyle(.borderless).foregroundStyle(accent)
            }
        }
    }

    private var timeString: String {
        let s = Int(model.elapsed)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func waveform(color: Color) -> some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(Array(model.levels.enumerated()), id: \.offset) { _, l in
                Capsule().fill(color.opacity(0.9))
                    .frame(width: 3, height: 3 + CGFloat(l) * 17)
            }
        }
        .frame(height: 20)
        .animation(.easeOut(duration: 0.08), value: model.levels)
    }
}

// MARK: - App context

enum AppContextDetector {
    private static let personal: Set<String> = [
        "com.apple.MobileSMS", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "org.telegram.desktop",
        "org.whispersystems.signal-desktop", "com.hnc.Discord", "com.facebook.archon", "com.facebook.archon.developerID",
    ]
    private static let work: Set<String> = [
        "com.tinyspeck.slackmacgap", "com.microsoft.teams2", "com.microsoft.teams", "Cisco-Systems.Spark",
        "notion.id", "com.linear", "us.zoom.xos", "com.microsoft.Word", "com.apple.iWork.Pages",
        "com.microsoft.Powerpoint", "com.microsoft.Excel", "com.microsoft.onenote.mac",
    ]
    private static let email: Set<String> = [
        "com.apple.mail", "com.microsoft.Outlook", "com.readdle.smartemail-Mac", "com.superhuman.electron",
        "it.bloop.airmail2", "com.freron.MailMate",
    ]
    private static let aiApps: Set<String> = ["com.anthropic.claudefordesktop", "com.openai.chat"]
    private static let browsers: Set<String> = [
        "com.google.Chrome", "com.brave.Browser", "com.apple.Safari", "com.microsoft.edgemac", "company.thebrowser.Browser",
        "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]

    static func category(bundleID: String?, windowTitle: String?) -> AppCategory {
        guard let id = bundleID else { return .other }
        if personal.contains(id) { return .personal }
        if work.contains(id) || id.hasPrefix("com.atlassian") { return .work }
        if email.contains(id) { return .email }
        if aiApps.contains(id) || Settings.shared.isExcluded(id) && id != Bundle.main.bundleIdentifier { return .code }
        if browsers.contains(id), let t = windowTitle?.lowercased() {
            if ["gmail", "outlook", "inbox", "proton mail", "yahoo mail", "fastmail"].contains(where: t.contains) { return .email }
            if ["slack", "teams", "notion", "linear", "jira", "confluence", "asana", "google docs"].contains(where: t.contains) { return .work }
            if ["whatsapp", "messenger", "telegram", "discord", "instagram"].contains(where: t.contains) { return .personal }
            if ["chatgpt", "claude", "gemini", "perplexity", "github", "stack overflow", "colab"].contains(where: t.contains) { return .code }
        }
        return .other
    }
}

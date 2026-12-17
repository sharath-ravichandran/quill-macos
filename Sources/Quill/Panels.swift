import AppKit
import SwiftUI

/// A floating panel that never steals focus from the app being typed in, so the caret and
/// selection in the target field stay put while the user clicks our buttons.
final class FloatingPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show<V: View>(_ view: V, below anchorAX: CGRect) {
        let host = FirstMouseHostingView(rootView: view)
        contentView = host
        let size = host.fittingSize
        var origin = AX.toCocoa(anchorAX).origin
        origin.y -= size.height + 6
        let screen = NSScreen.screens.first { $0.frame.contains(AX.toCocoa(anchorAX).origin) } ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            if origin.y < vf.minY { origin.y = AX.toCocoa(anchorAX).maxY + 6 }  // flip above
            origin.x = min(max(origin.x, vf.minX + 4), vf.maxX - size.width - 4)
        }
        setFrame(NSRect(origin: origin, size: size), display: true)
        orderFrontRegardless()
    }

    var screenFrame: CGRect { isVisible ? frame : .zero }
}

final class FirstMouseHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Styling

private func swiftColor(_ k: IssueKind) -> Color { Color(nsColor: Palette.color(k)) }

private struct PillButton: ButtonStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(color.opacity(configuration.isPressed ? 0.75 : 1), in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct QuietButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.06), in: RoundedRectangle(cornerRadius: 5))
    }
}

private struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.1)))
            .padding(1)
    }
}

// MARK: - Suggestion card

struct IssueRow: View {
    let issue: Issue
    let onAccept: () -> Void
    let onDismiss: () -> Void
    let onLearn: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(swiftColor(issue.kind)).frame(width: 7, height: 7)
                Text(issue.title.uppercased())
                    .font(.system(size: 10, weight: .bold)).tracking(0.6)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(issue.message.prefix(1).uppercased() + issue.message.dropFirst())
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(issue.original)
                    .strikethrough(true, color: swiftColor(issue.kind))
                    .foregroundStyle(.secondary)
                    .font(.system(size: 13))
                    .lineLimit(3)
                if issue.replacement.isEmpty {
                    Text("No suggestions").font(.system(size: 12)).foregroundStyle(.tertiary)
                } else {
                    Image(systemName: "arrow.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.tertiary)
                    Button(action: onAccept) { Text(issue.replacement).lineLimit(3).multilineTextAlignment(.leading) }
                        .buttonStyle(PillButton(color: swiftColor(issue.kind)))
                }
            }
            HStack(spacing: 6) {
                Button("Dismiss", action: onDismiss).buttonStyle(QuietButton())
                if let onLearn { Button("Add to dictionary", action: onLearn).buttonStyle(QuietButton()) }
            }
        }
    }
}

struct SuggestionCard: View {
    let issue: Issue
    let onAccept: () -> Void
    let onDismiss: () -> Void
    let onLearn: (() -> Void)?

    var body: some View {
        IssueRow(issue: issue, onAccept: onAccept, onDismiss: onDismiss, onLearn: onLearn)
            .padding(14)
            .frame(width: 320, alignment: .leading)
            .modifier(CardBackground())
    }
}

// MARK: - Assistant panel (opened from the badge)

@MainActor
final class AssistantModel: ObservableObject {
    enum Rewrite: Equatable { case none, working(String), done(String, String), failed(String) }
    @Published var issues: [Issue] = []
    @Published var checking = false
    @Published var status: String?
    @Published var rewrite: Rewrite = .none
    @Published var hasSelection = false

    var onAccept: (Issue) -> Void = { _ in }
    var onDismiss: (Issue) -> Void = { _ in }
    var onAcceptAll: (IssueKind?) -> Void = { _ in }
    var onRewrite: (OllamaClient.RewriteStyle) -> Void = { _ in }
    var onApplyRewrite: (String) -> Void = { _ in }
    var onClose: () -> Void = {}
}

struct AssistantPanel: View {
    @ObservedObject var model: AssistantModel

    private var errors: Int { model.issues.filter { $0.kind == .error }.count }
    private var suggestions: Int { model.issues.count - errors }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if case .none = model.rewrite { issueList } else { rewriteResult }
            Divider()
            rewriteBar
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
        .modifier(CardBackground())
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Quill").font(.system(size: 14, weight: .bold))
            if errors > 0 { countChip(errors, "correctness", .error) }
            if suggestions > 0 { countChip(suggestions, "clarity", .suggestion) }
            if model.checking { ProgressView().controlSize(.small) }
            Spacer()
            Button { model.onClose() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
        }
    }

    private func countChip(_ n: Int, _ label: String, _ k: IssueKind) -> some View {
        Text("\(n) \(label)")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(swiftColor(k))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(swiftColor(k).opacity(0.12), in: Capsule())
    }

    @ViewBuilder private var issueList: some View {
        if let status = model.status {
            Text(status).font(.system(size: 12)).foregroundStyle(.orange)
        }
        if model.issues.isEmpty {
            Text(model.checking ? "Checking your writing…" : "Looking good — no issues found.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .padding(.vertical, 6)
        } else {
            HStack(spacing: 6) {
                if errors > 0 { Button("Fix all errors") { model.onAcceptAll(.error) }.buttonStyle(PillButton(color: swiftColor(.error))) }
                Button("Accept all") { model.onAcceptAll(nil) }.buttonStyle(PillButton(color: swiftColor(.suggestion)))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(model.issues) { issue in
                        IssueRow(issue: issue, onAccept: { model.onAccept(issue) },
                                 onDismiss: { model.onDismiss(issue) }, onLearn: nil)
                        if issue.id != model.issues.last?.id { Divider() }
                    }
                }
                .padding(.trailing, 6)
            }
            .frame(maxHeight: 380)
        }
    }

    @ViewBuilder private var rewriteResult: some View {
        switch model.rewrite {
        case .none: EmptyView()
        case .working(let style):
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Rewriting (\(style))…").font(.system(size: 13)) }
        case .failed(let msg):
            Text(msg).font(.system(size: 12)).foregroundStyle(.orange)
            Button("Back") { model.rewrite = .none }.buttonStyle(QuietButton())
        case let .done(style, text):
            Text("\(style.uppercased()) REWRITE").font(.system(size: 10, weight: .bold)).tracking(0.6).foregroundStyle(.secondary)
            ScrollView {
                Text(text).font(.system(size: 13)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 260)
            HStack(spacing: 6) {
                Button(model.hasSelection ? "Replace selection" : "Replace text") { model.onApplyRewrite(text) }
                    .buttonStyle(PillButton(color: swiftColor(.suggestion)))
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }.buttonStyle(QuietButton())
                Button("Back") { model.rewrite = .none }.buttonStyle(QuietButton())
            }
        }
    }

    private var rewriteBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.hasSelection ? "REWRITE SELECTION" : "REWRITE TEXT")
                .font(.system(size: 10, weight: .bold)).tracking(0.6).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(OllamaClient.RewriteStyle.allCases, id: \.self) { style in
                    Button(style.rawValue) { model.onRewrite(style) }.buttonStyle(QuietButton())
                }
            }
        }
    }
}

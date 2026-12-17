import AppKit
import ApplicationServices

enum Palette {
    /// Grammarly-style correctness red, #E9435E. Approximation: Grammarly doesn't publish this value.
    static let error = NSColor(srgbRed: 233 / 255, green: 67 / 255, blue: 94 / 255, alpha: 1)
    static let suggestion = NSColor(srgbRed: 0.18, green: 0.45, blue: 0.95, alpha: 1)
    /// Grammarly brand green, #15C39A (Pantone 3385 C).
    static let ok = NSColor(srgbRed: 21 / 255, green: 195 / 255, blue: 154 / 255, alpha: 1)
    static let idle = NSColor(srgbRed: 0.55, green: 0.57, blue: 0.62, alpha: 1)

    static func color(_ k: IssueKind) -> NSColor { k == .error ? error : suggestion }
}

/// Borderless, transparent, click-through window placed exactly over the focused text field.
final class OverlayWindow: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false  // panels default to hiding whenever Quill (e.g. the Hub) loses focus
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// A placed issue: where its underline sits on screen (AX coordinates).
struct PlacedIssue {
    let issue: Issue
    let rects: [CGRect]
}

/// Draws the underlines. Pure presentation: geometry is computed off the main thread by
/// `FocusTracker.layout`.
@MainActor
final class OverlayController {
    private let window = OverlayWindow()
    private let view = UnderlineView()
    private(set) var placed: [PlacedIssue] = []
    /// Visible frame of the field, AX coordinates.
    private(set) var fieldFrame: CGRect?

    var highlightedID: String? {
        didSet { if oldValue != highlightedID { view.highlightedID = highlightedID; view.needsDisplay = true } }
    }

    init() {
        window.contentView = view
    }

    func hide() {
        placed = []
        fieldFrame = nil
        window.orderOut(nil)
    }

    /// Only keep underlines for issues that still exist (the analyzer may have moved on since
    /// the geometry was measured).
    func apply(_ g: FieldGeometry, current issues: [Issue]) {
        let ids = Set(issues.map(\.id))
        let placed = g.placed.filter { ids.contains($0.issue.id) }
        self.placed = placed
        fieldFrame = g.frame
        let padded = g.frame.insetBy(dx: -4, dy: -4)
        let cocoa = AX.toCocoa(padded)
        if window.frame != cocoa { window.setFrame(cocoa, display: false) }
        view.origin = padded.origin
        view.placed = placed
        view.highlightedID = highlightedID
        view.needsDisplay = true
        if !window.isVisible { window.orderFrontRegardless() }
    }

    /// Drop underlines that no longer match an issue, without waiting for new geometry.
    func prune(to issues: [Issue]) {
        let ids = Set(issues.map(\.id))
        guard placed.contains(where: { !ids.contains($0.issue.id) }) else { return }
        placed = placed.filter { ids.contains($0.issue.id) }
        view.placed = placed
        view.needsDisplay = true
    }

    func issue(at axPoint: CGPoint) -> PlacedIssue? {
        placed.first { p in p.rects.contains { $0.insetBy(dx: -1, dy: -3).contains(axPoint) } }
    }
}

final class UnderlineView: NSView {
    var placed: [PlacedIssue] = []
    var origin: CGPoint = .zero
    var highlightedID: String?

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        for p in placed {
            let color = Palette.color(p.issue.kind)
            for r in p.rects {
                let local = r.offsetBy(dx: -origin.x, dy: -origin.y)
                if p.issue.id == highlightedID {
                    color.withAlphaComponent(0.16).setFill()
                    NSBezierPath(roundedRect: local.insetBy(dx: -1, dy: 0), xRadius: 2, yRadius: 2).fill()
                }
                color.setFill()
                let line = CGRect(x: local.minX, y: local.maxY - 1.5, width: local.width, height: 2)
                NSBezierPath(roundedRect: line, xRadius: 1, yRadius: 1).fill()
            }
        }
    }
}

// MARK: - Badge

/// The little round indicator in the bottom-right corner of the field (like Grammarly's).
final class BadgeWindow: NSPanel {
    let badge = BadgeView()

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: BadgeWindow.size, height: BadgeWindow.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        contentView = badge
    }
    override var canBecomeKey: Bool { false }

    static let size: CGFloat = 18

    /// Single-line fields: vertically centred at the right edge. Taller text areas: bottom-right
    /// corner. Always inside the field; only kept on screen when the field runs past its edge.
    func place(at fieldFrame: CGRect) {
        let size = Self.size
        let ax: CGRect
        if fieldFrame.height < 48 {
            ax = CGRect(x: fieldFrame.maxX - size - 6, y: fieldFrame.midY - size / 2, width: size, height: size)
        } else {
            ax = CGRect(x: fieldFrame.maxX - size - 8, y: fieldFrame.maxY - size - 8, width: size, height: size)
        }
        var f = AX.toCocoa(ax)
        if let sf = (NSScreen.screens.first { $0.frame.intersects(f) } ?? NSScreen.main)?.frame {
            f.origin.x = min(max(f.minX, sf.minX + 4), sf.maxX - size - 4)
            f.origin.y = min(max(f.minY, sf.minY + 4), sf.maxY - size - 4)
        }
        if frame != f { setFrame(f, display: true) }
        if !isVisible { orderFrontRegardless() }
    }
}

final class BadgeView: NSView {
    enum State: Equatable { case idle, checking, clean, issues(errors: Int, suggestions: Int), offline, lowMemory }
    var state: State = .idle { didSet { if oldValue != state { needsDisplay = true } } }
    var onClick: (() -> Void)?
    private var spin: CGFloat = 0
    private var timer: Timer?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func viewDidMoveToWindow() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
            guard let self, self.state == .checking else { return }
            self.spin += 0.2
            self.needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let circle = NSBezierPath(ovalIn: r)
        let fill: NSColor
        var label = ""
        switch state {
        case .idle: fill = Palette.idle
        case .checking: fill = Palette.idle
        case .clean: fill = Palette.ok
        case .offline: fill = Palette.idle; label = "!"
        case .lowMemory: fill = Palette.idle; label = "‖"  // AI checks paused, spelling still live
        case let .issues(e, s):
            fill = e > 0 ? Palette.error : Palette.suggestion
            let n = e + s
            label = n > 99 ? "99+" : "\(n)"
        }
        fill.setFill()
        circle.fill()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        circle.lineWidth = 1
        circle.stroke()

        if state == .checking {
            let arc = NSBezierPath()
            let c = CGPoint(x: bounds.midX, y: bounds.midY)
            let start = spin * 180 / .pi
            arc.appendArc(withCenter: c, radius: r.width / 2 - 3, startAngle: start, endAngle: start + 260)
            arc.lineWidth = 1.6
            NSColor.white.setStroke()
            arc.stroke()
        } else if state == .clean {
            let check = NSBezierPath()
            // Tick scaled to the circle so it stays centred at any badge size.
            let w = r.width
            check.move(to: CGPoint(x: r.minX + w * 0.27, y: r.minY + w * 0.50))
            check.line(to: CGPoint(x: r.minX + w * 0.44, y: r.minY + w * 0.33))
            check.line(to: CGPoint(x: r.minX + w * 0.73, y: r.minY + w * 0.66))
            check.lineWidth = 1.6
            check.lineCapStyle = .round
            NSColor.white.setStroke()
            check.stroke()
        } else if !label.isEmpty {
            let font = NSFont.systemFont(ofSize: label.count > 2 ? 7 : 10, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
            let size = (label as NSString).size(withAttributes: attrs)
            (label as NSString).draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attrs)
        }
    }
}

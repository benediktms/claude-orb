import AppKit

// MARK: - Spring

/// A damped spring on one scalar, integrated with semi-implicit Euler. Damping
/// sits below critical, so a card overshoots its slot and settles back into it.
/// `delay` staggers a card behind the one before it.
struct Spring {
    static let stiffness: CGFloat = 280
    static let damping: CGFloat = 18

    var value: CGFloat
    var target: CGFloat
    var velocity: CGFloat = 0
    var delay: CGFloat = 0

    mutating func step(_ dt: CGFloat) {
        if delay > 0 { delay -= dt; return }
        velocity += (Spring.stiffness * (target - value) - Spring.damping * velocity) * dt
        value += velocity * dt
    }

    var settled: Bool { delay <= 0 && abs(target - value) < 0.001 && abs(velocity) < 0.001 }
}

// MARK: - Session card

/// Clicking jumps to the session's terminal. This consumes mouseDown, so the
/// window is dragged by the orb or the gaps, not by a card.
final class CardView: NSVisualEffectView {
    var sessionID = ""
    private var hovering = false

    /// .activeAlways because the overlay is never the active app, and
    /// .inVisibleRect so the area follows the frame without rebuilding.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        NSCursor.pointingHand.set()
        refresh()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        NSCursor.arrow.set()
        refresh()
    }

    private func refresh() {
        material = hovering ? .selection : .hudWindow
        isEmphasized = hovering
        layer?.borderWidth = hovering ? 1 : 0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.30).cgColor
    }

    override func mouseDown(with event: NSEvent) { focusInCmux(sessionID: sessionID) }
}

/// Shared with `App`, which sizes the panel and the springs from it.
let cardHeight: CGFloat = 88

func card(_ row: Row, width: CGFloat) -> CardView {
    let height = cardHeight
    let view = CardView(frame: NSRect(x: 0, y: 0, width: width, height: height))
    view.sessionID = row.session.sessionId
    view.material = .hudWindow
    view.state = .active
    view.blendingMode = .behindWindow
    view.wantsLayer = true
    view.layer?.cornerRadius = 14
    view.layer?.masksToBounds = true

    let icon = NSImageView(frame: NSRect(x: width - 34, y: (height - 20) / 2, width: 20, height: 20))
    icon.image = NSImage(systemSymbolName: row.session.orb.symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 18, weight: .semibold))
    icon.contentTintColor = row.session.orb.color
    view.addSubview(icon)

    let textWidth = width - 14 - 44
    let clip = NSMutableParagraphStyle()
    clip.lineBreakMode = .byTruncatingTail

    // Every text line of the card, top to bottom, each with the vertical space
    // it takes. A line whose every segment is missing is never added, which is
    // what lets a card carry three lines or five.
    var stack: [(text: NSAttributedString, height: CGFloat)] = []
    func add(_ parts: [(String, NSColor)], _ font: NSFont, _ lineHeight: CGFloat) {
        let text = NSMutableAttributedString()
        for (body, colour) in parts where !body.isEmpty {
            text.append(NSAttributedString(string: (text.length == 0 ? "" : "  ") + body, attributes: [
                .font: font, .paragraphStyle: clip, .foregroundColor: colour]))
        }
        if text.length > 0 { stack.append((text, lineHeight)) }
    }

    // Where the session is, then what it is running as. Separate lines because
    // a long branch name would otherwise truncate the effort and model away.
    let mono = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
    var place: [(String, NSColor)] = []
    if let git = row.git {
        place = [(git.repo, .secondaryLabelColor), (git.branch, branchColor)]
    }
    var spec: [(String, NSColor)] = []
    if let effort = row.snapshot.effort {
        spec.append((effort.symbol + " " + effort.rawValue, effortColor))
    }
    if row.snapshot.model != .unknown {
        spec.append((row.snapshot.model.rawValue, claudeOrange))
    }

    add(place, mono, 14)
    add(spec, mono, 14)
    // The cmux tab the session lives in, which is what the user named it. A
    // session outside cmux has no tab and falls back to the roster's name.
    add([((row.tabName ?? row.session.name).truncated(34), .white)],
        .systemFont(ofSize: 12, weight: .semibold), 17)
    // What it last said, then what it is doing now.
    add([(row.message?.truncated(38) ?? "", .white)], .systemFont(ofSize: 11), 15)
    add([(row.session.label, .secondaryLabelColor)], .systemFont(ofSize: 11), 14)

    // Centred as a block, so a card missing a line stays centred rather than
    // leaving a gap where that line would have been.
    var y = (height + stack.reduce(0) { $0 + $1.height }) / 2
    for (text, lineHeight) in stack {
        y -= lineHeight
        let field = NSTextField(labelWithAttributedString: text)
        field.frame = NSRect(x: 14, y: y, width: textWidth, height: lineHeight)
        view.addSubview(field)
    }

    view.toolTip = "\(row.tabName ?? row.session.name) — \(row.session.cwd)"
        + "\n\n\(row.message ?? "")\n\nClick to jump to this session"
    return view
}

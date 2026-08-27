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

func card(_ row: Row, width: CGFloat) -> CardView {
    let height: CGFloat = 74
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

    // Two meta lines, stacked down from the top: where the session is, then what
    // it is running as. They are separate lines because a long branch name would
    // otherwise truncate the effort and model away entirely.
    let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
    let clip = NSMutableParagraphStyle()
    clip.lineBreakMode = .byTruncatingTail
    func meta(_ parts: [(String, NSColor)]) -> NSAttributedString? {
        let line = NSMutableAttributedString()
        for (text, colour) in parts {
            line.append(NSAttributedString(string: (line.length == 0 ? "" : "  ") + text, attributes: [
                .font: font, .paragraphStyle: clip, .foregroundColor: colour]))
        }
        return line.length == 0 ? nil : line
    }

    var place: [(String, NSColor)] = []
    if let git = row.git {
        place.append((git.repo, .secondaryLabelColor))
        place.append((git.branch, branchColor))
    }
    var spec: [(String, NSColor)] = []
    if let effort = row.snapshot.effort {
        spec.append((effort.symbol + " " + effort.rawValue, effortColor))
    }
    if row.snapshot.model != .unknown {
        spec.append((row.snapshot.model.rawValue, claudeOrange))
    }

    let lines = [meta(place), meta(spec)].compactMap { $0 }
    for (i, line) in lines.enumerated() {
        let field = NSTextField(labelWithAttributedString: line)
        field.frame = NSRect(x: 14, y: height - 22 - CGFloat(i) * 14, width: textWidth, height: 14)
        view.addSubview(field)
    }

    // Half the height each missing line frees, so the card stays centred.
    let centringLift = CGFloat(2 - lines.count) * 7

    let title = NSTextField(labelWithString: (row.message ?? row.session.name).truncated(34))
    title.frame = NSRect(x: 14, y: 21 + centringLift, width: textWidth, height: 16)
    title.font = .systemFont(ofSize: 12, weight: .semibold)
    title.textColor = .white
    view.addSubview(title)

    let subtitle = NSTextField(labelWithString: row.session.label)
    subtitle.frame = NSRect(x: 14, y: 5 + centringLift, width: textWidth, height: 14)
    subtitle.font = .systemFont(ofSize: 11)
    subtitle.textColor = .secondaryLabelColor
    view.addSubview(subtitle)

    view.toolTip = "\(row.session.name) — \(row.session.cwd)\n\n\(row.message ?? "")\n\nClick to jump to this session"
    return view
}

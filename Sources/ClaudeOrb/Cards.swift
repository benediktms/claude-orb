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

/// Shared with `App`, which sizes the panel and the springs from it.
let cardHeight: CGFloat = 88
let cardRadius: CGFloat = 22

/// Clicking jumps to the session's terminal. This consumes mouseDown, so the
/// window is dragged by the orb or the gaps, not by a card.
///
/// The card is a plain view holding two things: a `GlassPane`, which draws the
/// glass, and the text over it.
final class CardView: NSView {
    var sessionID = ""

    private let pane: GlassPane

    init(frame: NSRect, content: NSView, radius: CGFloat) {
        pane = GlassPane(frame: NSRect(origin: .zero, size: frame.size), radius: radius)
        super.init(frame: frame)
        pane.autoresizingMask = [.width, .height]
        addSubview(pane)
        addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError("cards are never loaded from a nib") }

    /// .activeAlways because the overlay is never the active app, and
    /// .inVisibleRect so the area follows the frame without rebuilding.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    /// The pane eases towards the highlight itself, frame by frame, so the card
    /// lights up and releases smoothly rather than switching.
    override func mouseEntered(with event: NSEvent) {
        NSCursor.pointingHand.set()
        pane.hovering = true
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
        pane.hovering = false
    }

    override func mouseDown(with event: NSEvent) { focusInCmux(sessionID: sessionID) }
}

func card(_ row: Row, width: CGFloat) -> CardView {
    let height = cardHeight
    let frame = NSRect(x: 0, y: 0, width: width, height: height)
    let content = NSView(frame: frame)

    let icon = NSImageView(frame: NSRect(x: width - 34, y: (height - 20) / 2, width: 20, height: 20))
    icon.image = NSImage(systemSymbolName: row.session.orb.symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 18, weight: .semibold))
    icon.contentTintColor = row.session.orb.cardTint
    content.addSubview(icon)

    let textWidth = width - 14 - 44
    let clip = NSMutableParagraphStyle()
    clip.lineBreakMode = .byTruncatingTail

    // The pane is see-through, so light text needs contrast of its own over a
    // white window. A shadow does that without dimming the glass, which a scrim
    // would. Kept tight — a wide blur behind five lines of text hazes the whole
    // card and costs it the look of glass.

    // Every text line of the card, top to bottom, each with the vertical space
    // it takes. A line whose every segment is missing is never added, which is
    // what lets a card carry three lines or five.
    // Inverted with the palette: a black halo behind black text only muddies it.
    let halo = NSShadow()
    halo.shadowColor = (lightDesktop ? NSColor.white : NSColor.black).withAlphaComponent(0.5)
    halo.shadowBlurRadius = 2
    halo.shadowOffset = NSSize(width: 0, height: lightDesktop ? 1 : -1)

    var stack: [(text: NSAttributedString, height: CGFloat)] = []
    func add(_ parts: [(String, NSColor)], _ font: NSFont, _ lineHeight: CGFloat) {
        let text = NSMutableAttributedString()
        for (body, colour) in parts where !body.isEmpty {
            text.append(NSAttributedString(string: (text.length == 0 ? "" : "  ") + body, attributes: [
                .font: font, .paragraphStyle: clip, .foregroundColor: colour, .shadow: halo]))
        }
        if text.length > 0 { stack.append((text, lineHeight)) }
    }

    // Where the session is, then what it is running as. Separate lines because
    // a long branch name would otherwise truncate the effort and model away.
    let quiet = cardQuiet
    let mono = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
    var place: [(String, NSColor)] = []
    if let git = row.git {
        // The repo name is the card's first line, and in light mode it carries the
        // emphasis colour with the tab name. In dark mode it stays a quiet line,
        // which is what it has always been.
        place = [(git.repo, lightDesktop ? cardInk : quiet), (git.branch, branchColor)]
    }
    var spec: [(String, NSColor)] = []
    if let effort = row.snapshot.effort {
        spec.append((effort.symbol + " " + effort.rawValue, effort.color))
    }
    if row.snapshot.model != .unknown {
        spec.append((row.snapshot.model.rawValue, claudeOrange))
    }

    add(place, mono, 14)
    add(spec, mono, 14)
    // The cmux tab the session lives in, which is what the user named it. A
    // session outside cmux has no tab and falls back to the roster's name.
    add([((row.tabName ?? row.session.name).truncated(34), cardInk)],
        .systemFont(ofSize: 12, weight: .semibold), 17)
    // What it last said, then what it is doing now.
    add([(row.message?.truncated(38) ?? "", cardInk)], .systemFont(ofSize: 11), 15)
    add([(row.session.label, quiet)], .systemFont(ofSize: 11), 14)

    // Centred as a block, so a card missing a line stays centred rather than
    // leaving a gap where that line would have been.
    var y = (height + stack.reduce(0) { $0 + $1.height }) / 2
    for (text, lineHeight) in stack {
        y -= lineHeight
        let field = NSTextField(labelWithAttributedString: text)
        field.frame = NSRect(x: 14, y: y, width: textWidth, height: lineHeight)
        content.addSubview(field)
    }

    let view = CardView(frame: frame, content: content, radius: cardRadius)
    view.sessionID = row.session.sessionId
    view.toolTip = "\(row.tabName ?? row.session.name) — \(row.session.cwd)"
        + "\n\n\(row.message ?? "")\n\nClick to jump to this session"
    return view
}

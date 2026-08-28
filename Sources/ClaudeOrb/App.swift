import AppKit
import MetalKit

// MARK: - App

final class App: NSObject, NSApplicationDelegate {
    private let width: CGFloat = 320
    private let orbSize: CGFloat = 148
    private let controls: CGFloat = 34
    private let gap: CGFloat = 8

    private var rows: [Row] = []
    private var expanded = true
    private var rendered = ""   // signature of what the cards currently show
    private var cardsFromOrbUpward: [CardView] = []
    private var springs: [Spring] = []
    private var motion: Timer?
    private var hidden = false

    private lazy var panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 144),
                                     styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered,
                                     defer: false)
    private let root = NSView()
    private lazy var orb = OrbView(frame: NSRect(x: 0, y: 0, width: orbSize, height: orbSize))
    private let chevron = NSButton()
    private let badge = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")

    func applicationDidFinishLaunching(_ note: Notification) {
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.contentView = root

        let menu = NSMenu()
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        root.menu = menu   // right-click anywhere: subviews without a menu walk up to this

        chevron.bezelStyle = .circular
        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Collapse")
        chevron.target = self
        chevron.action = #selector(toggle)
        root.addSubview(chevron)

        badge.wantsLayer = true
        badge.layer?.cornerRadius = 10
        badge.isHidden = true
        badgeLabel.font = .systemFont(ofSize: 11, weight: .bold)
        badgeLabel.alignment = .center
        badgeLabel.textColor = .white
        badge.addSubview(badgeLabel)
        root.addSubview(badge)

        root.addSubview(orb)

        if let visible = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: visible.maxX - width - 20, y: visible.minY + 40))
        }
        panel.orderFrontRegardless()

        poll()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in self.poll() }

        if CommandLine.arguments.contains("--auto-hide") {
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self.setHidden(app?.bundleIdentifier == cmuxBundleID)
            }
            setHidden(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == cmuxBundleID)
        }
    }

    /// The overlay reports on sessions the user cannot see. In cmux they are
    /// already on screen, so there it only covers them up.
    private func setHidden(_ hide: Bool) {
        guard hide != hidden else { return }
        hidden = hide
        if !hide { orb.isPaused = false }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = hide ? 0.32 : 0.24
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.panel.animator().alphaValue = hide ? 0 : 1
        }, completionHandler: {
            if self.hidden { self.orb.isPaused = true }
        })
    }

    @objc private func toggle() {
        expanded.toggle()
        chevron.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.up",
                                accessibilityDescription: nil)
        retarget()
    }

    /// Cards nearest the orb lead on the way out and trail on the way back, so
    /// the stack unrolls and rolls up rather than moving as a block.
    private func retarget() {
        for i in springs.indices {
            springs[i].target = expanded ? 1 : 0
            springs[i].delay = 0.035 * CGFloat(expanded ? i : springs.count - 1 - i)
        }
        guard motion == nil else { return }
        motion = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in self.step() }
    }

    private func step() {
        var running = false
        for i in springs.indices {
            springs[i].step(1.0 / 60)
            if !springs[i].settled { running = true }
        }
        place()
        if !running {
            motion?.invalidate()
            motion = nil
        }
    }

    /// Derives every frame from the springs. The panel is sized from the cards
    /// rather than its own spring, so an overshooting card is never clipped.
    private func place() {
        let base = controls + orbSize
        var top = base
        for (i, view) in cardsFromOrbUpward.enumerated() {
            let slot = base + gap + CGFloat(i) * (cardHeight + gap)
            let progress = springs[i].value
            view.frame.origin = NSPoint(x: 0, y: base + (slot - base) * progress)
            view.alphaValue = min(max(progress, 0), 1)
            view.isHidden = progress <= 0
            if !view.isHidden { top = max(top, view.frame.maxY + gap) }
        }
        badge.alphaValue = 1 - min(max(springs.first?.value ?? 0, 0), 1)

        let origin = panel.frame.origin
        panel.setFrame(NSRect(x: origin.x, y: origin.y, width: width, height: max(base, top)),
                       display: true)
    }

    private let polling = DispatchQueue(label: "orb.poll", qos: .utility)
    private var tabs: [String: String] = [:]
    private var polls = 0

    private func poll() {
        polling.async {
            if self.polls % 5 == 0 { self.tabs = cmuxTabNames(surfaces: cmuxBoundSurfaces()) }
            self.polls += 1
            let tabs = self.tabs
            let rows = liveSessions().map { Row(session: $0, snapshot: snapshot($0),
                                                git: gitContext($0.cwd),
                                                tabName: tabs[$0.sessionId]) }
            DispatchQueue.main.async {
                self.rows = rows
                self.layout()
            }
        }
    }

    /// Rebuilds the cards outright on every poll — cheap at this size, and
    /// cheaper than diffing. Panel grows upward: the origin is the bottom-left,
    /// so the orb never moves as cards come and go.
    private func layout() {
        // Rebuilding drops the pointer's hover state, so only rebuild on a
        // real change — otherwise the highlight would blink every poll.
        let signature = rows.map { "\($0.session.pid)|\($0.session.status ?? "")|"
                                 + "\($0.session.waitingFor ?? "")|\($0.message ?? "")|\($0.git?.repo ?? "")/\($0.git?.branch ?? "")"
                                 + "|\($0.snapshot.model)|\($0.snapshot.effort?.rawValue ?? "")|\($0.snapshot.agents)"
                                 + "|\($0.tabName ?? "")" }
            .joined(separator: ";")
            // The palette is baked into each card's attributed text, so a theme
            // switch has to rebuild them. Folded into the signature rather than
            // watched for: the poll is already running, and a couple of seconds
            // is not a latency anyone notices on a theme switch.
            + (lightDesktop ? "|light" : "|dark")
        if signature == rendered { return }
        rendered = signature

        cardsFromOrbUpward.forEach { $0.removeFromSuperview() }

        // The chrome AppKit draws for us — the chevron's bezel — has to match
        // the card glass, which follows the system. Forcing it dark in light mode
        // put a dark disc under a light pane; leaving it light in dark mode put a
        // pale disc on a dark desktop, which is what this was here to stop.
        panel.appearance = NSAppearance(named: lightDesktop ? .aqua : .darkAqua)

        let sessions = rows.map(\.session)
        orb.setBalls(balls(rows))

        chevron.frame = NSRect(x: (width - 24) / 2, y: 5, width: 24, height: 24)
        orb.frame = NSRect(x: (width - orbSize) / 2, y: controls, width: orbSize, height: orbSize)

        badge.isHidden = rows.isEmpty
        badge.frame = NSRect(x: (width - 24) / 2 + 26, y: 7, width: 20, height: 20)
        badge.layer?.backgroundColor = (present(sessions).first ?? .none).color.cgColor
        // A text field draws from the top of its frame, so centre the fitted
        // text inside the circle rather than filling it.
        badgeLabel.stringValue = "\(rows.count)"
        badgeLabel.sizeToFit()
        badgeLabel.frame.origin = NSPoint(x: (badge.frame.width - badgeLabel.frame.width) / 2,
                                          y: (badge.frame.height - badgeLabel.frame.height) / 2)

        cardsFromOrbUpward = rows.reversed().map { card($0, width: width) }
        cardsFromOrbUpward.forEach(root.addSubview)

        let settledValue: CGFloat = expanded ? 1 : 0
        springs = cardsFromOrbUpward.map { _ in Spring(value: settledValue, target: settledValue) }
        place()
    }
}

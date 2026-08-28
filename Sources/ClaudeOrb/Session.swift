import AppKit
import simd

// MARK: - Status

enum Orb: CaseIterable {
    case waiting, busy, idle, none   // declaration order == severity order

    /// Fixed per status. Never averaged into one colour; a mixed roster shows
    /// each of these as its own region in the orb.
    var color: NSColor {
        switch self {
        case .waiting: return NSColor(srgbRed: 1.00, green: 0.64, blue: 0.16, alpha: 1)
        case .busy:    return NSColor(srgbRed: 0.20, green: 0.56, blue: 0.98, alpha: 1)
        case .idle:    return NSColor(srgbRed: 0.20, green: 0.78, blue: 0.45, alpha: 1)
        case .none:    return NSColor(srgbRed: 0.46, green: 0.47, blue: 0.54, alpha: 1)
        }
    }

    var symbol: String {
        switch self {
        case .waiting: return "exclamationmark.circle.fill"
        case .busy:    return "ellipsis.circle.fill"
        case .idle:    return "checkmark.circle.fill"
        case .none:    return "circle"
        }
    }
}

struct Session: Decodable {
    let pid: Int
    let cwd: String
    let sessionId: String
    let name: String
    /// Absent on a session the roster has not classified yet. Optional because
    /// one such entry would otherwise fail the decode of the whole array and
    /// empty the orb.
    let status: String?
    let waitingFor: String?
    let startedAt: Double?
    let messagingSocketPath: String?

    var orb: Orb {
        switch status ?? "" {
        case "waiting": return .waiting
        case "busy":    return .busy
        default:        return .idle
        }
    }

    var label: String {
        switch orb {
        case .waiting: return (waitingFor ?? "waiting").capitalizedFirst
        case .busy:    return "Working"
        default:       return "Ready"
        }
    }
}

extension String {
    var capitalizedFirst: String { isEmpty ? self : prefix(1).uppercased() + dropFirst() }

    /// Single-line and short enough for a card.
    func truncated(_ limit: Int) -> String {
        let flat = split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count <= limit ? flat : flat.prefix(limit).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// The most balls the orb draws — sessions first, then their subagents. Past
/// this the roster is still counted on the badge, but the shell stops gaining
/// lobes. Must match `maxLobes` in `Orb.metal`.
let maxOrbLobes = 10

extension NSColor {
    var vector: simd_float4 {
        let c = usingColorSpace(.sRGB) ?? self
        return simd_float4(Float(c.redComponent), Float(c.greenComponent),
                           Float(c.blueComponent), 1)
    }
}

extension Orb {
    var vector: simd_float4 { color.vector }

    /// The status glyph on a card. These colours are picked to glow on a dark
    /// pane; over a light one they need chroma rather than brightness, so each
    /// channel is squared and the result renormalised on the strongest one. That
    /// leaves the strongest channel exactly where it was and drops only the weak
    /// ones — the hue deepens instead of the colour dimming.
    ///
    /// Two knobs: `push` is how far towards that squared colour to go, and `dim`
    /// is brightness. Taken all the way, blue came out hard — busy is the most
    /// saturated of the four to begin with, so it is the one the push bites
    /// hardest on, and it is why this stops part way rather than special-casing
    /// a single status.
    var cardTint: NSColor {
        guard lightDesktop else { return color }
        let push = 0.55, dim = 0.85
        let c = color.usingColorSpace(.sRGB) ?? color
        let rgb = [c.redComponent, c.greenComponent, c.blueComponent]
        let peak = max(rgb.max() ?? 1, 1e-4)
        let deep = rgb.map { ($0 + push * ($0 * $0 / peak - $0)) * dim }
        return NSColor(srgbRed: deep[0], green: deep[1], blue: deep[2], alpha: 1)
    }

    /// Declaration order is severity order.
    var severity: Int { Orb.allCases.firstIndex(of: self) ?? Orb.allCases.count }
}

/// The statuses actually present, most severe first.
func present(_ sessions: [Session]) -> [Orb] {
    Orb.allCases.filter { orb in sessions.contains { $0.orb == orb } }
}

/// Lobe drift. Idle is one nearly round ball; each busy session pushes the
/// lobes further apart. Capped so the blob never breaks into separate balls.
func lobeSpread(busy: Int) -> Float {
    0.46 + 0.020 * Float(min(busy, 5))
}

/// How fast the lobes orbit. Faster than the interior swirl, because a
/// silhouette that takes a minute to change does not read as moving at all.
func lobeRate(busy: Int) -> Float {
    1.6 + 0.35 * Float(min(busy, 5))
}

func excitement(hover: Bool, dragging: Bool) -> (glow: Float, spin: Float) {
    dragging ? (1.0, 1.0) : (hover ? 0.6 : 0.0, 0.0)
}

/// Whether the machine is in light mode. Read from the application, not from the
/// panel or a view: the panel forces its own appearance so that the chrome
/// AppKit draws for us matches the card glass, and asking a view would get that
/// forced setting back rather than the machine's.
var lightDesktop: Bool {
    NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
}

// Two palettes. The dark-mode accents are pale tints, which is what reads on a
// dark pane and what washes out on a light one; the light-mode counterparts are
// not darker versions of them but *more saturated* ones. Darkening was the first
// attempt and it produced muddy navy and brown — on a light pane an accent is
// picked out by its chroma, so the luminance only has to come down far enough to
// let that chroma show. Computed rather than stored, so a theme switch needs
// nothing invalidated.

/// The card's emphasis lines — the cmux tab name and its first line. Computed
/// rather than stored, so a theme switch needs nothing invalidated.
var cardInk: NSColor { lightDesktop ? .black : .white }

/// Its supporting lines. Opaque rather than `.secondaryLabelColor`, which is
/// half-alpha: over glass that composites towards the pane and thins away.
var cardQuiet: NSColor { NSColor(white: lightDesktop ? 0.18 : 0.80, alpha: 1) }

var branchColor: NSColor {
    lightDesktop ? NSColor(srgbRed: 0.00, green: 0.24, blue: 0.92, alpha: 1)
                 : NSColor(srgbRed: 0.56, green: 0.73, blue: 0.94, alpha: 1)
}

/// Claude orange, from the same theme, lifted about a fifth. Not the orange the
/// waiting status uses — that one is a signal, and neither a model name nor a
/// helper is. The lift is for the card glass: orange sits mid-brightness, so it
/// is the one accent the pane cannot pull far enough away from on its own. On a
/// light pane it goes the other way: further into the red, where the hue has
/// somewhere to go that is not simply paler.
var claudeOrange: NSColor {
    lightDesktop ? NSColor(srgbRed: 0.82, green: 0.18, blue: 0.00, alpha: 1)
                 : NSColor(srgbRed: 253 / 255, green: 140 / 255, blue: 103 / 255, alpha: 1)
}

// MARK: - Model and effort

/// Which model a session's last assistant turn ran on, read from the
/// transcript. Sizes the ball: the heavier the model, the bigger it draws.
enum Model: String, CaseIterable {
    case haiku, fable, sonnet, opus, unknown

    /// Matches both the alias a subagent's meta file stores ("sonnet") and the
    /// full id an assistant entry stores ("claude-haiku-4-5-20251001"), so a
    /// dated id keeps working when the date changes.
    init(id: String?) {
        guard let id = id?.lowercased() else { self = .unknown; return }
        self = Model.allCases.first { $0 != .unknown && id.contains($0.rawValue) } ?? .unknown
    }

    // ponytail: hand-tuned ladder, not a token count. Fable sits between haiku
    // and sonnet on a guess — move the number, nothing else depends on it.
    var scale: Float {
        switch self {
        case .opus:    return 1.00
        case .sonnet:  return 0.84
        case .fable:   return 0.72
        case .haiku:   return 0.62
        case .unknown: return 0.80
        }
    }
}

/// Reasoning effort of the last assistant turn. `high` and up crackle, harder
/// the higher it goes. `xhigh` is not on Claude Code's own ladder — the API
/// takes it and a transcript can carry it, so it sits between the two.
enum Effort: String {
    case low, medium, high, xhigh, max

    var intensity: Float {
        switch self {
        case .low, .medium, .high: return 0
        case .xhigh:        return 0.62
        case .max:          return 1.00
        }
    }

    /// The colour Claude Code's own effort slider draws this rung in, sampled
    /// from it, with a saturated counterpart for the light pane.
    var color: NSColor {
        func pick(_ light: (Int, Int, Int), _ dark: (Int, Int, Int)) -> NSColor {
            let c = lightDesktop ? light : dark
            return NSColor(srgbRed: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255,
                           blue: CGFloat(c.2) / 255, alpha: 1)
        }
        switch self {
        case .low:    return pick((176, 116, 0),  (253, 192, 53))
        case .medium: return pick((15, 122, 61),  (75, 186, 106))
        case .high:   return pick((102, 15, 235), (178, 186, 246))
        case .xhigh:  return pick((122, 34, 232), (178, 136, 251))
        case .max:    return pick((192, 32, 28),  (234, 95, 92))
        }
    }

    /// Claude Code's own ladder, from `constants/figures.ts`.
    var symbol: String {
        switch self {
        case .low:    return "\u{25CB}"   // ○
        case .medium: return "\u{25D0}"   // ◐
        case .high:   return "\u{25CF}"   // ●
        case .xhigh:  return "\u{25CF}"
        case .max:    return "\u{25C9}"   // ◉
        }
    }
}

// MARK: - Balls

/// One ball inside the shell. Colour is status, radius is model, and a
/// subagent's ball is a shrunken version of the same thing — so a helper on
/// opus still reads as bigger than a helper on haiku.
struct Ball {
    let orb: Orb
    let model: Model
    var effort: Effort?
    var child = false

    static let childShrink: Float = 0.20

    var radius: Float { model.scale * (child ? Ball.childShrink : 1) }

    /// rgb is the colour, w is the radius — the shader ignored the alpha
    /// channel, so the radius rides along in the buffer already there.
    ///
    /// A helper is white rather than a status colour: it has no status
    /// of its own to report, and one hue for "someone else's agent" separates
    /// the fleet from the roster at a glance.
    var vector: simd_float4 {
        var v = child ? NSColor.white.vector : orb.vector
        v.w = radius
        return v
    }

    /// How hard this ball crackles. Its own value, not the orb's: effort is a
    /// property of the session, so one ball can be arcing while the next is
    /// calm. Only while it is actually working — a session sitting at the
    /// prompt is not reasoning, whatever effort it will use when it resumes.
    /// ponytail: a helper is a few points across, where a filament lands below
    /// the pixel and only sparkles. Give them arcs back if they ever grow.
    var arc: Float { (orb == .busy && !child) ? (effort?.intensity ?? 0) : 0 }
}

/// Every ball the shell should show: sessions most severe first, each followed
/// by its own running subagents, truncated to what the shader can hold.
func balls(_ rows: [Row]) -> [Ball] {
    let ordered = rows.sorted { $0.session.orb.severity < $1.session.orb.severity }
    let sessions = ordered.map {
        Ball(orb: $0.session.orb, model: $0.snapshot.model, effort: $0.snapshot.effort)
    }
    // Subagents run while their parent is busy, so they all take .busy — the
    // roster has no per-agent status to read. Effort they inherit: the meta
    // file records the model they were given but not the effort, so the
    // parent's is the closest thing to the truth without another file read.
    let helpers = ordered.flatMap { row in
        row.snapshot.agents.map {
            Ball(orb: .busy, model: $0, effort: row.snapshot.effort, child: true)
        }
    }
    return Array((sessions + helpers).prefix(maxOrbLobes))
}

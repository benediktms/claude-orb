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
    let status: String
    let waitingFor: String?

    var orb: Orb {
        switch status {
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

/// The most sessions the orb draws as balls. Past this the roster is still
/// counted on the badge, but the shell stops gaining lobes.
let maxOrbLobes = 6

extension Orb {
    var vector: simd_float4 {
        let c = color.usingColorSpace(.sRGB) ?? color
        return simd_float4(Float(c.redComponent), Float(c.greenComponent),
                           Float(c.blueComponent), 1)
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

let branchColor = NSColor(srgbRed: 0.56, green: 0.73, blue: 0.94, alpha: 1)

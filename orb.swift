#!/usr/bin/env swift
// Floating overlay showing the live status of every Claude Code session on this
// machine. See README.md for the data sources, the tuning knobs, and the known
// limits.
//
// Run:  swift orb.swift
// Test: swift orb.swift --selftest
import AppKit
import MetalKit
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

let branchColor = NSColor(srgbRed: 0.56, green: 0.73, blue: 0.94, alpha: 1)

// MARK: - Shelling out

/// A login shell so PATH matches the user's terminal, whether the overlay was
/// launched from a shell or from Finder.
func shell(_ command: String) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-lc", command]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

func liveSessions() -> [Session] {
    guard let json = shell("claude agents --json") else { return [] }
    return (try? JSONDecoder().decode([Session].self, from: Data(json.utf8))) ?? []
}

/// Latest assistant text for a session, read from its transcript.
///
/// The transcript is only ever used for message *text* — status comes from
/// `claude agents --json`. Anthropic documents the entry format as internal
/// and liable to change, so every step here fails soft to nil.
/// Known gap: cwd paths over 200 chars are stored truncated + hashed, which
/// this does not reproduce, so those sessions show no message.
func latestMessage(_ session: Session) -> String? {
    let root = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        ?? NSHomeDirectory() + "/.claude"
    let encoded = String(session.cwd.map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "-" })
    let url = URL(fileURLWithPath: "\(root)/projects/\(encoded)/\(session.sessionId).jsonl")

    guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? fh.close() }
    let end = (try? fh.seekToEnd()) ?? 0
    try? fh.seek(toOffset: end > 65_536 ? end - 65_536 : 0)
    guard let data = try? fh.readToEnd() else { return nil }

    // Reverse order; the first (possibly half-) line fails to parse and is skipped.
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              obj["isSidechain"] as? Bool != true,
              obj["type"] as? String == "assistant",
              let message = obj["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else { continue }
        let text = blocks
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined(separator: " ")
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
    }
    return nil
}

struct GitContext {
    let repo: String
    let branch: String
}

/// The repository and branch for the session's working directory, nil outside a
/// repo. One `rev-parse` yields both; a detached HEAD reports "HEAD".
func gitContext(_ cwd: String) -> GitContext? {
    let escaped = cwd.replacingOccurrences(of: "'", with: "'\\''")
    guard let out = shell("git -C '\(escaped)' rev-parse --show-toplevel --abbrev-ref HEAD 2>/dev/null") else { return nil }
    let lines = out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    guard lines.count == 2, let repo = lines[0].split(separator: "/").last, !lines[1].isEmpty else { return nil }
    return GitContext(repo: String(repo), branch: lines[1])
}

struct Row {
    let session: Session
    let message: String?
    let git: GitContext?
}

// MARK: - Jumping to a session in cmux

let cmuxBundleID = "com.cmuxterm.app"

/// One cmux tab. `sessionID` is the Claude session cmux resumed into it, which
/// cmux calls the resume binding's checkpoint id — it equals the session id
/// `claude agents --json` reports, so the match is an identity, not a heuristic.
struct CmuxSurface {
    let id: String
    let paneID: String
    let sessionID: String
}

/// Decodes the workspace UUIDs out of `cmux rpc system.tree`.
func cmuxWorkspaces(tree: Data) -> [String] {
    guard let root = try? JSONSerialization.jsonObject(with: tree) as? [String: Any],
          let windows = root["windows"] as? [[String: Any]] else { return [] }
    return windows.flatMap { ($0["workspaces"] as? [[String: Any]] ?? []) }
                  .compactMap { $0["id"] as? String }
}

/// Decodes `cmux rpc surface.list`, keeping only surfaces bound to a session.
func cmuxSurfaces(list: Data) -> [CmuxSurface] {
    guard let root = try? JSONSerialization.jsonObject(with: list) as? [String: Any],
          let surfaces = root["surfaces"] as? [[String: Any]] else { return [] }
    return surfaces.compactMap { surface in
        guard let id = surface["id"] as? String,
              let pane = surface["pane_id"] as? String,
              let binding = surface["resume_binding"] as? [String: Any],
              let session = binding["checkpoint_id"] as? String else { return nil }
        return CmuxSurface(id: id, paneID: pane, sessionID: session)
    }
}

/// Focuses the exact cmux tab running this session.
///
/// `surface.focus` selects the tab and switches to its workspace; it leaves
/// keyboard focus on whichever pane already had it, so `pane.focus` follows.
/// Resolved on click rather than on every poll — fresher, and free when unused.
/// Sessions running outside cmux match nothing and the click is a no-op.
func focusInCmux(sessionID: String) {
    DispatchQueue.global(qos: .userInitiated).async {
        guard let tree = shell("cmux rpc system.tree")?.data(using: .utf8) else { return }
        for workspace in cmuxWorkspaces(tree: tree) {
            guard let list = shell("cmux rpc surface.list '{\"workspace_id\":\"\(workspace)\"}'")?
                    .data(using: .utf8),
                  let hit = cmuxSurfaces(list: list).first(where: { $0.sessionID == sessionID })
            else { continue }
            _ = shell("cmux rpc surface.focus '{\"surface_id\":\"\(hit.id)\"}'"
                      + " && cmux rpc pane.focus '{\"pane_id\":\"\(hit.paneID)\"}'")
            activateCmux()
            return
        }
    }
}

/// cmux's own focus commands move focus *within* cmux; they do not make it the
/// frontmost application. This overlay is a non-activating panel and never
/// becomes active itself, so nothing raises cmux unless we ask for it.
func activateCmux() {
    let workspace = NSWorkspace.shared
    guard let url = workspace.urlForApplication(withBundleIdentifier: cmuxBundleID) else { return }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    workspace.openApplication(at: url, configuration: configuration)
}

// MARK: - Shader

/// uv arrives in [-1,1] across the (square) view. The shell occupies roughly
/// 0.54 of that, leaving room for the outer glow.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

constant float tight = 3.0;          // lobe falloff; lower fuses them more
constant float coreRadius = 0.68;
constant float bound = 1.70;         // encloses every lobe, so the march can stop
constant int   steps = 48;
constant int   maxLobes = 6;
constant float camera = 2.6;         // eye distance; smaller exaggerates depth
constant float3 sheen = float3(0.66, 0.76, 0.96);

struct Uniforms {
    float  lobeTime;
    float  spread;
    int    count;
};

struct VOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VOut vmain(uint vid [[vertex_id]]) {
    float2 tri[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    VOut o;
    o.pos = float4(tri[vid], 0, 1);
    o.uv  = tri[vid];
    return o;
}

// Session i's 3D centre in xyz and its radius in w. Two angles advance at
// different rates, so a session wanders over its orbit sphere and passes both
// in front of and behind the others. The golden angle spaces the starts.
static inline float4 lobe(int i, float t, float spread) {
    float f = float(i);
    float a = t * (0.34 + 0.09 * f) + 2.39996 * f;
    float b = t * (0.23 + 0.07 * f) + 1.61803 * f;
    float orbit = spread * (0.72 + 0.28 * fract(f * 0.618));
    return float4(orbit * cos(a) * cos(b),
                  orbit * sin(a),
                  orbit * cos(a) * sin(b),
                  0.60 - 0.03 * f);
}

// Lobe centres for this frame, relaxed so no two balls overlap. Purely a
// function of the uniforms, so every fragment agrees and the clamped push
// introduces no shading artefact. Returns the clamped session count.
static inline int placeLobes(float t, float spread, int count, thread float4 *s) {
    int n = clamp(count, 0, maxLobes);
    for (int i = 0; i < n; ++i) { s[i] = lobe(i, t, spread); }

    // Two passes of gentle mutual repulsion: any pair closer than their
    // combined ball radii drifts apart along the line joining them. The gain
    // stays low, because a stiff push visibly snaps.
    for (int pass = 0; pass < 2; ++pass) {
        for (int i = 0; i < n; ++i) {
            float3 push = float3(0.0);
            for (int j = 0; j < n; ++j) {
                if (j == i) { continue; }
                float3 d = s[i].xyz - s[j].xyz;
                float  l = max(length(d), 1e-3);
                float  gapWanted = (s[i].w + s[j].w) * 0.58;
                if (l < gapWanted) { push += d / l * (gapWanted - l) * 0.10; }
            }
            s[i].xyz += push;
        }
    }

    // Keep them inside the shell, or the repulsion would eventually eject one.
    for (int i = 0; i < n; ++i) {
        float r = length(s[i].xyz);
        if (r > 0.70) { s[i].xyz *= 0.70 / r; }
    }
    return n;
}

// Signed height of the shell: positive inside, zero at the surface. A core plus
// one lobe per session, fused by a softmax of sphere caps and normalised by the
// bound on that sum — smooth in every derivative, so no crease appears where
// lobes meet. `grad` receives the analytic gradient, which is the normal.
static inline float shellField(float3 p, int count, thread const float4 *lobes,
                               thread float3 &grad) {
    float  s0 = tight / (coreRadius * coreRadius);
    float  w0 = exp(-s0 * dot(p, p));
    float  F  = w0;
    float3 G  = -2.0 * s0 * w0 * p;
    for (int i = 0; i < count; ++i) {
        float4 s = lobes[i];
        float3 d = p - s.xyz;
        float  k = tight / (s.w * s.w);
        float  w = exp(-k * dot(d, d));
        F += w;
        G -= 2.0 * k * w * d;
    }
    F = max(F, 1e-8);
    float ceiling = 1.0 + log(float(1 + count)) / tight;
    grad = G / (F * tight) / ceiling;
    return (1.0 + log(F) / tight) / ceiling;
}

fragment float4 fmain(VOut in [[stage_in]],
                      constant Uniforms &u [[buffer(0)]],
                      constant float4 *sessionColour [[buffer(1)]]) {
    float2 sp = in.uv / 0.66;
    float4 lobes[maxLobes];
    int    n = placeLobes(u.lobeTime, u.spread, u.count, lobes);

    // Perspective, not orthographic: the ray fans out from the eye, so a lobe
    // nearer the viewer covers more pixels than the same lobe further back.
    float3 eye = float3(0.0, 0.0, camera);
    float3 ray = normalize(float3(sp, 0.0) - eye);
    float  mid = dot(-eye, ray);
    float  gap = mid * mid - (dot(eye, eye) - bound * bound);
    if (gap <= 0.0) { return float4(0.0); }
    gap = sqrt(gap);
    float near = max(mid - gap, 0.0);

    // Front to back, so a nearer ball absorbs the light of the ones behind it
    // without any sorting.
    float  dt      = (mid + gap - near) / float(steps);
    float3 emitted = float3(0.0);
    float3 aura    = float3(0.0);
    float  covered = 0.0;
    float  through = 1.0;
    float  nearest = -1e9;
    float3 nrm     = -ray;
    bool   entered = false;

    for (int i = 0; i < steps; ++i) {
        float3 p = eye + ray * (near + (float(i) + 0.5) * dt);
        float3 grad;
        float  h = shellField(p, n, lobes, grad);
        nearest = max(nearest, h);
        if (h <= 0.0) { continue; }
        if (!entered) { entered = true; nrm = normalize(grad); }

        for (int j = 0; j < n; ++j) {
            float4 s = lobes[j];
            float3 d = p - s.xyz;
            float  ballRadius = s.w * 0.62;
            float  q  = dot(d, d) / (ballRadius * ballRadius);
            float  r  = sqrt(q);

            // Three shells to a ball: the body, a white-hot centre, and a thin
            // bright skin at its own limb, so each one reads as a lit bubble
            // rather than a flat disc of colour.
            float  bulk = exp(-tight * q);
            float  core = exp(-tight * 3.0 * q);
            float  skin = exp(-26.0 * (r - 0.96) * (r - 0.96));
            float  density = clamp((bulk * 0.35 + core * 7.0 + skin * 4.0) * dt, 0.0, 1.0);
            float3 tint = mix(sessionColour[j].rgb, float3(1.0, 0.98, 0.94),
                              clamp(core * 1.6, 0.0, 1.0));
            emitted += tint * (1.0 + 0.7 * skin) * density * through;
            covered += density * through;
            through *= 1.0 - density;

            // A wide, unoccluded bleed, kept faint: enough to tint the dark
            // volume around a ball, not enough to wash the shell out.
            aura += sessionColour[j].rgb * exp(-tight * 0.16 * q) * dt * 0.14;
        }
    }

    float3 sun  = normalize(float3(-0.42, 0.70, 0.58));
    float  diff = clamp(dot(nrm, sun), 0.0, 1.0);
    float  fres = clamp(1.0 - abs(dot(nrm, ray)), 0.0, 1.0);

    // Soap-bubble glass: all but invisible face-on, a bright thin wall at the
    // limb, plus a tight specular so the shell catches highlights the way a
    // wet film does. Frosting it milky hid the balls and killed the depth.
    float3 glass  = mix(float3(0.42, 0.58, 0.86), sheen, fres)
                  * (0.45 + 0.55 * diff)
                  + pow(diff, 30.0) * 1.7;
    float  shellA = clamp(0.05 + 0.95 * pow(fres, 2.1), 0.0, 1.0);

    // The balls sit *over* the glass rather than adding to it. Adding washed
    // their hue out, because the glass film is nearly white.
    float  cover  = clamp(covered, 0.0, 1.0);
    float3 ball   = emitted / max(covered, 1e-4);
    float3 body   = mix(glass, ball, cover) + aura;
    float  mist   = clamp(dot(aura, float3(0.33)), 0.0, 0.5);
    float  bodyA  = clamp(shellA + (1.0 - shellA) * (cover + mist), 0.0, 1.0);

    // One continuous alpha across body and halo. Fading the body out *before*
    // the halo begins leaves a transparent annulus, which reads as a black ring.
    float edge = smoothstep(-0.02, 0.02, nearest);
    float halo = 0.22 * pow(clamp(1.0 + nearest / 0.55, 0.0, 1.0), 3.0);
    float lit  = edge * bodyA;
    float a    = lit + halo * (1.0 - edge);
    float3 c   = mix(sheen, body, lit / max(a, 1e-4));
    return float4(c * a, a);
}
"""

struct Uniforms {
    var lobeTime: Float = 0
    var spread: Float = 0
    var count: Int32 = 0
}

// MARK: - Orb view

final class OrbView: MTKView, MTKViewDelegate {
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var colours: [simd_float4] = [simd_float4()]
    private var count: Int32 = 0
    private var lastFrame = CACurrentMediaTime()
    private var spread = lobeSpread(busy: 0)
    private var targetSpread = lobeSpread(busy: 0)
    private var lobePhase: Float = 0
    private var lobeSpeed = lobeRate(busy: 0)
    private var targetLobeSpeed = lobeRate(busy: 0)

    init(frame: NSRect) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            fatalError("no Metal device")
        }
        self.queue = queue
        self.pipeline = OrbView.makePipeline(device)
        super.init(frame: frame, device: device)

        delegate = self
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColorMake(0, 0, 0, 0)
        layer?.isOpaque = false
        (layer as? CAMetalLayer)?.isOpaque = false
        enableSetNeedsDisplay = false
        isPaused = false
        preferredFramesPerSecond = 30      // a slow swirl; 60 buys nothing but battery drain
    }

    override var isOpaque: Bool { false }

    /// One ball per session, most severe first, capped at `maxOrbLobes`.
    func setSessions(_ orbs: [Orb]) {
        let shown = Array(orbs.prefix(maxOrbLobes))
        colours = shown.isEmpty ? [simd_float4()] : shown.map(\.vector)
        count = Int32(shown.count)

        let busy = orbs.filter { $0 == .busy }.count
        targetSpread = lobeSpread(busy: busy)
        targetLobeSpeed = lobeRate(busy: busy)
    }

    required init(coder: NSCoder) { fatalError() }

    static func makePipeline(_ device: MTLDevice) -> MTLRenderPipelineState {
        let library = try! device.makeLibrary(source: shaderSource, options: nil)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "vmain")
        d.fragmentFunction = library.makeFunction(name: "fmain")
        let attachment = d.colorAttachments[0]!
        attachment.pixelFormat = .bgra8Unorm
        attachment.isBlendingEnabled = true          // shader emits premultiplied alpha
        attachment.sourceRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try! device.makeRenderPipelineState(descriptor: d)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let pass = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        let now = CACurrentMediaTime()
        let dt = Float(min(now - lastFrame, 0.1))   // clamped so a stall cannot jump the phase
        lastFrame = now
        spread += (targetSpread - spread) * 0.04    // ease into the new velocity
        lobeSpeed += (targetLobeSpeed - lobeSpeed) * 0.04
        lobePhase += dt * lobeSpeed

        var u = Uniforms(lobeTime: lobePhase, spread: spread, count: count)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        colours.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }
}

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
    let height: CGFloat = 60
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
    let centringLift: CGFloat = row.git == nil ? 9 : 0
    if let git = row.git {
        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        let clip = NSMutableParagraphStyle()
        clip.lineBreakMode = .byTruncatingTail
        let line = NSMutableAttributedString(
            string: git.repo,
            attributes: [.font: font, .paragraphStyle: clip,
                         .foregroundColor: NSColor.secondaryLabelColor])
        line.append(NSAttributedString(
            string: "  " + git.branch,
            attributes: [.font: font, .paragraphStyle: clip, .foregroundColor: branchColor]))

        let context = NSTextField(labelWithAttributedString: line)
        context.frame = NSRect(x: 14, y: 38, width: textWidth, height: 14)
        view.addSubview(context)
    }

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

// MARK: - Self-test

if CommandLine.arguments.contains("--selftest") {
    func s(_ status: String) -> Session {
        Session(pid: 1, cwd: "/tmp", sessionId: "x", name: "n", status: status, waitingFor: nil)
    }
    precondition(present([]).isEmpty)
    precondition(present([s("idle"), s("busy")]) == [.busy, .idle])          // severity order
    precondition(present([s("busy"), s("busy")]) == [.busy])                 // deduped
    precondition(present([s("wat")]) == [.idle])                             // unknown -> idle
    precondition("a  b\nc".truncated(10) == "a b c")
    precondition("abcdefghij".truncated(5) == "abcde…")
    precondition(s("waiting").label == "Waiting")
    precondition(lobeSpread(busy: 0) > 0)
    precondition(lobeSpread(busy: 3) > lobeSpread(busy: 1))
    precondition(lobeSpread(busy: 99) == lobeSpread(busy: 5))
    precondition(lobeRate(busy: 0) > 0)
    precondition(lobeRate(busy: 99) == lobeRate(busy: 5))
    precondition(Orb.waiting.severity < Orb.busy.severity)
    precondition(Orb.busy.severity < Orb.idle.severity)
    precondition(Orb.busy.vector.z > Orb.busy.vector.y)

    var spring = Spring(value: 0, target: 1, delay: 0.1)
    spring.step(1.0 / 60)
    precondition(spring.value == 0)
    var peak: CGFloat = 0
    for _ in 0..<600 { spring.step(1.0 / 60); peak = max(peak, spring.value) }
    precondition(peak > 1.05)
    precondition(spring.settled && abs(spring.value - 1) < 0.001)

    precondition(gitContext("/Users") == nil)
    precondition(gitContext(FileManager.default.currentDirectoryPath)?.repo == "claude-orb")
    precondition(gitContext(FileManager.default.currentDirectoryPath)?.branch.isEmpty == false)

    let tree = Data("""
    {"windows": [{"id": "W1", "workspaces": [{"id": "WS1"}, {"id": "WS2"}]}]}
    """.utf8)
    precondition(cmuxWorkspaces(tree: tree) == ["WS1", "WS2"])
    precondition(cmuxWorkspaces(tree: Data("{}".utf8)).isEmpty)

    let list = Data("""
    {"surfaces": [
      {"id": "S1", "pane_id": "P1", "resume_binding": {"checkpoint_id": "sess-a"}},
      {"id": "S2", "pane_id": "P2", "resume_binding": null},
      {"id": "S3", "pane_id": "P3"}
    ]}
    """.utf8)
    precondition(cmuxSurfaces(list: list).count == 1)
    precondition(cmuxSurfaces(list: list).first?.sessionID == "sess-a")
    precondition(cmuxSurfaces(list: list).first?.paneID == "P1")

    precondition(NSWorkspace.shared.urlForApplication(withBundleIdentifier: cmuxBundleID) != nil,
                 "cmux not installed under the expected bundle id")

    // Compiles the shader without opening a window — catches Metal syntax errors.
    let device = MTLCreateSystemDefaultDevice()!
    _ = OrbView.makePipeline(device)

    let live = liveSessions()
    precondition(!live.isEmpty, "expected at least this session")
    precondition(live.contains { latestMessage($0) != nil }, "expected one readable transcript")
    print("ok")
    exit(0)
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate {
    private let width: CGFloat = 320
    private let orbSize: CGFloat = 148
    private let controls: CGFloat = 34
    private let cardHeight: CGFloat = 60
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

        // --always-on keeps it visible over cmux, which is the only way to see
        // the orb while working on the orb.
        if !CommandLine.arguments.contains("--always-on") {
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

    private func poll() {
        DispatchQueue.global(qos: .utility).async {
            let rows = liveSessions().map { Row(session: $0, message: latestMessage($0),
                                              git: gitContext($0.cwd)) }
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
        let signature = rows.map { "\($0.session.pid)|\($0.session.status)|"
                                 + "\($0.session.waitingFor ?? "")|\($0.message ?? "")|\($0.git?.repo ?? "")/\($0.git?.branch ?? "")" }
            .joined(separator: ";")
        if signature == rendered { return }
        rendered = signature

        cardsFromOrbUpward.forEach { $0.removeFromSuperview() }

        let sessions = rows.map(\.session)
        orb.setSessions(sessions.map(\.orb).sorted { $0.severity < $1.severity })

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

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

import AppKit
import MetalKit
import simd

/// The shader is its own `.metal` file so an editor treats it as Metal, and is
/// compiled at launch: SwiftPM has no Metal build step, so there is no
/// metallib to load. `--selftest` builds the pipeline, which is where a bad
/// shader surfaces.
///
/// uv arrives in [-1,1] across the (square) view. The shell occupies roughly
/// 0.54 of that, leaving room for the outer glow.
func metalSource(_ name: String) -> String {
    guard let url = Bundle.module.url(forResource: name, withExtension: "metal"),
          let source = try? String(contentsOf: url, encoding: .utf8) else {
        fatalError("\(name).metal is missing from the bundle")
    }
    return source
}

let shaderSource = metalSource("Orb")

/// Field for field, and in this order, the same as `Uniforms` in `Orb.metal`.
struct Uniforms {
    var lobeTime: Float = 0
    var spread: Float = 0
    var count: Int32 = 0
    var glow: Float = 0
    var spin: Float = 0
    var backdropOrigin = simd_float2()   // where our rect starts inside the capture
    var backdropSize = simd_float2(1, 1) // and how much of the capture it spans
}

// MARK: - Orb view

final class OrbView: MTKView, MTKViewDelegate {
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var colours: [simd_float4] = [simd_float4()]
    private var targetColours: [simd_float4] = [simd_float4()]
    private var count: Int32 = 0
    private var lastFrame = CACurrentMediaTime()
    private var spread = lobeSpread(busy: 0)
    private var targetSpread = lobeSpread(busy: 0)
    private var lobePhase: Float = 0
    private var lobeSpeed = lobeRate(busy: 0)
    private var targetLobeSpeed = lobeRate(busy: 0)
    private let desktop: Desktop
    private var hover = false
    private var dragging = false
    private var grabOffsetOnScreen = NSPoint.zero
    private var glow: Float = 0
    private var spin: Float = 0
    private var arcs: [Float] = [0]
    private var targetArcs: [Float] = [0]

    init(frame: NSRect) {
        self.queue = Graphics.queue
        self.pipeline = OrbView.makePipeline(Graphics.device)
        self.desktop = Graphics.desktop
        super.init(frame: frame, device: Graphics.device)

        delegate = self
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColorMake(0, 0, 0, 0)
        layer?.isOpaque = false
        (layer as? CAMetalLayer)?.isOpaque = false
        enableSetNeedsDisplay = false
        isPaused = false
        // The swirl itself would be happy at 30, but the shell refracts the live
        // desktop now, so anything moving behind the orb stutters if we lag it.
        preferredFramesPerSecond = 60
    }

    override var isOpaque: Bool { false }

    // ponytail: the tracking rect is the whole square view, so the transparent
    // corners count as hover too. Mask it to the shell if that ever reads wrong.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }

    // We move the panel ourselves rather than leaning on
    // `isMovableByWindowBackground`, because that drag runs its own event loop
    // and we would never see the mouse go back up.
    // Screen coordinates, not a delta against the moving window: that is a
    // feedback loop, and the panel jitters.
    override func mouseDown(with event: NSEvent) {
        dragging = true
        let mouse = NSEvent.mouseLocation
        let origin = window?.frame.origin ?? .zero
        grabOffsetOnScreen = NSPoint(x: mouse.x - origin.x, y: mouse.y - origin.y)
    }

    override func mouseDragged(with event: NSEvent) {
        let mouse = NSEvent.mouseLocation
        window?.setFrameOrigin(NSPoint(x: mouse.x - grabOffsetOnScreen.x, y: mouse.y - grabOffsetOnScreen.y))
    }

    override func mouseUp(with event: NSEvent) { dragging = false }

    /// One ball per session and per running subagent, already ordered and
    /// capped by `balls(_:)`. Colour is status, w is the model's radius, and
    /// both ease, so a session changing model swells rather than pops.
    func setBalls(_ shown: [Ball]) {
        let wanted = shown.isEmpty ? [simd_float4()] : shown.map(\.vector)
        // Only the slots already on screen ease; one that has just appeared, or
        // the whole set after an empty orb, starts at its own colour, because
        // fading a new ball up out of black reads as a glitch.
        colours = count == 0 ? wanted : matched(colours, to: wanted)
        targetColours = wanted
        count = Int32(shown.count)
        let sparks = shown.isEmpty ? [0] : shown.map(\.arc)
        arcs = count == 0 ? sparks : matched(arcs, to: sparks)
        targetArcs = sparks

        let busy = shown.filter { $0.orb == .busy }.count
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
        for i in colours.indices {                 // and wash into the new status colours
            colours[i] += (targetColours[i] - colours[i]) * 0.08
        }
        lobeSpeed += (targetLobeSpeed - lobeSpeed) * 0.04
        let want = excitement(hover: hover, dragging: dragging)
        glow += (want.glow - glow) * 0.10
        spin += (want.spin - spin) * 0.06
        // Lightning strikes in and fades out, so it comes up four times faster
        // than it goes down; matched rates read as a crossfade.
        for i in arcs.indices {
            arcs[i] += (targetArcs[i] - arcs[i]) * (targetArcs[i] > arcs[i] ? 0.20 : 0.055)
        }
        lobePhase += dt * lobeSpeed * (1 + 1.8 * spin)

        var u = Uniforms(lobeTime: lobePhase, spread: spread, count: count,
                         glow: glow, spin: spin)

        // Our own rect mapped into whatever the capture currently covers, worked
        // out fresh every frame rather than assumed: that is what keeps a frame
        // arriving a moment late registered under the orb instead of sliding.
        // The capture has to cover every glass surface in the panel, not just the
        // orb: each card refracts its own slice of it.
        if let panel = window?.frame { desktop.follow(panel) }
        if let mine = window?.convertToScreen(convert(bounds, to: nil)) {
            let seen = desktop.captured
            if seen.width > 0, seen.height > 0 {
                u.backdropOrigin = simd_float2(Float((mine.minX - seen.minX) / seen.width),
                                               Float((seen.maxY - mine.maxY) / seen.height))
                u.backdropSize = simd_float2(Float(mine.width / seen.width),
                                             Float(mine.height / seen.height))
            }
        }

        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(desktop.texture, index: 0)   // nil until granted
        colours.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        arcs.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }
}

/// `current` resized to `wanted`'s length: slots that survive keep the colour
/// they are showing, so they can ease, and a slot that has just appeared takes
/// its target straight away.
func matched<T>(_ current: [T], to wanted: [T]) -> [T] {
    wanted.indices.map { $0 < current.count ? current[$0] : wanted[$0] }
}

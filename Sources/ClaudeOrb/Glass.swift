import AppKit
import MetalKit
import simd

// MARK: - Shared graphics

/// One device, one queue, one capture, shared by the orb and every card.
///
/// The capture is the reason this exists. macOS renders a process's glass
/// materials — `NSGlassEffectView` and `NSVisualEffectView` alike — against
/// black for as long as that process runs a screen capture excluding itself,
/// which the orb's lens needs. So the cards cannot ask AppKit for glass, and
/// draw their own from the same captured texture instead. One stream serves
/// both; a second would double the cost for the same pixels.
enum Graphics {
    static let device: MTLDevice = {
        guard let device = MTLCreateSystemDefaultDevice() else { fatalError("no Metal device") }
        return device
    }()

    static let queue: MTLCommandQueue = {
        guard let queue = device.makeCommandQueue() else { fatalError("no Metal queue") }
        return queue
    }()

    static let desktop = Desktop(device: device)

    static let glass: MTLRenderPipelineState = GlassPane.makePipeline(device)
}

/// Field for field, and in this order, the same as `GlassUniforms` in
/// `Glass.metal`.
struct GlassUniforms: Equatable {
    var backdropOrigin = simd_float2()
    var backdropSize = simd_float2(1, 1)
    var size = simd_float2()
    var radius: Float = 0
    var highlight: Float = 0
    var hasBackdrop: Float = 0
    var light: Float = 0
}

// MARK: - Glass pane

/// The card's backdrop: a rounded pane that blurs and bends the desktop behind
/// it. Text is laid over it by `card(_:width:)` rather than inside it.
final class GlassPane: MTKView, MTKViewDelegate {
    /// Where the hover highlight is heading. The value chases it every frame, so
    /// lighting up and releasing are both smooth, and releasing is slower.
    var hovering = false

    private var highlight: Float = 0
    private let radius: CGFloat
    private var drawn: GlassUniforms?
    private var seen: UInt64 = 0

    init(frame: NSRect, radius: CGFloat) {
        self.radius = radius
        super.init(frame: frame, device: Graphics.device)
        delegate = self
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColorMake(0, 0, 0, 0)
        layer?.isOpaque = false
        (layer as? CAMetalLayer)?.isOpaque = false
        enableSetNeedsDisplay = false
        isPaused = false
        // ponytail: half the orb's rate. A card is a backdrop, not the subject,
        // and there are up to five of them. Raise it if dragging the panel ever
        // shows the cards lagging the orb.
        preferredFramesPerSecond = 30
    }

    required init(coder: NSCoder) { fatalError("panes are never loaded from a nib") }

    override var isOpaque: Bool { false }

    /// The pane must not eat the click that jumps to the session, nor the hover
    /// that lights the card: the card owns both.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func makePipeline(_ device: MTLDevice) -> MTLRenderPipelineState {
        let library = try! device.makeLibrary(source: metalSource("Glass"), options: nil)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "glassVertex")
        d.fragmentFunction = library.makeFunction(name: "glassFragment")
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
        let target: Float = hovering ? 1 : 0
        highlight += (target - highlight) * (hovering ? 0.22 : 0.12)

        let texture = Graphics.desktop.texture
        var u = GlassUniforms(size: simd_float2(Float(bounds.width), Float(bounds.height)),
                              radius: Float(radius),
                              highlight: highlight,
                              hasBackdrop: texture == nil ? 0 : 1,
                              // Read every frame, so switching the system theme
                              // is picked up on the next one with nothing to
                              // invalidate and no notification to subscribe to.
                              light: lightDesktop ? 1 : 0)

        // Our own rect mapped into whatever the capture currently covers, worked
        // out fresh every frame: a frame arriving late then still lands where it
        // belongs instead of sliding under the card.
        if let mine = window?.convertToScreen(convert(bounds, to: nil)) {
            let region = Graphics.desktop.captured
            if region.width > 0, region.height > 0 {
                u.backdropOrigin = simd_float2(Float((mine.minX - region.minX) / region.width),
                                              Float((region.maxY - mine.maxY) / region.height))
                u.backdropSize = simd_float2(Float(mine.width / region.width),
                                             Float(mine.height / region.height))
            } else {
                u.hasBackdrop = 0
            }
        }

        let generation = Graphics.desktop.generation
        guard drawn != u || seen != generation else { return }
        drawn = u
        seen = generation

        guard let pass = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let buffer = Graphics.queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        encoder.setRenderPipelineState(Graphics.glass)
        encoder.setFragmentBytes(&u, length: MemoryLayout<GlassUniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }
}

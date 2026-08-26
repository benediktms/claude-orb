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
let shaderSource: String = {
    guard let url = Bundle.module.url(forResource: "Orb", withExtension: "metal"),
          let source = try? String(contentsOf: url, encoding: .utf8) else {
        fatalError("Orb.metal is missing from the bundle")
    }
    return source
}()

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

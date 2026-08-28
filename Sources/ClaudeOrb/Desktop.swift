import AppKit
import CoreMedia
import CoreVideo
import Metal
import ScreenCaptureKit

/// Spare capture kept around the panel, in points on each side. Generous,
/// because leaving the captured region is the one thing that visibly breaks the
/// lens, and a wider region is far cheaper than that. Vertical is the larger of
/// the two: the panel grows upward as the cards unroll, and re-aiming waits for
/// it to settle.
private let padX = 150.0
private let padY = 280.0

/// The pixels behind the orb, as a Metal texture, so the shell can refract them.
/// Nothing cheaper can read behind-window content: `NSVisualEffectView` and
/// `NSGlassEffectView` are materials, and they blur rather than bend.
///
/// Needs the Screen Recording grant. Without it `texture` stays nil, the shader
/// takes its unrefracted path, and the orb looks exactly as it did before.
final class Desktop: NSObject, SCStreamOutput {
    /// The screen rect the frames cover. The renderer maps its own rect into
    /// this every frame, so a frame that arrives late is still placed exactly
    /// where it belongs instead of sliding about under the orb.
    private(set) var captured = CGRect.zero

    private let device: MTLDevice
    private let frames = DispatchQueue(label: "orb.desktop")
    private let gate = NSLock()
    private var cache: CVMetalTextureCache?
    private var stream: SCStream?
    private var starting = false
    private var held: CVMetalTexture?   // the texture is a view on this surface
    private var latest: MTLTexture?
    private lazy var blits = device.makeCommandQueue()
    private var mipped: [MTLTexture] = []   // two, so a frame is never blitted over while it is on screen
    private var next = 0
    private var source = CGRect.zero    // in points, from the display's top-left
    private var display: CGDirectDisplayID = 0
    private var scale = 2.0             // of the screen the orb is on
    private var previous = CGRect.zero  // where the orb was on the last frame
    private var aiming = false
    private var lag = 0.0               // seconds of delivery delay, summed
    private var lagged = 0

    private var delivered: UInt64 = 0

    var generation: UInt64 {
        gate.lock()
        defer { gate.unlock() }
        return delivered
    }

    /// The newest frame. Written on the capture queue and read on the render
    /// thread, so it goes through a lock rather than a hop to the main queue,
    /// which cost a whole frame of latency for nothing.
    var texture: MTLTexture? {
        gate.lock()
        defer { gate.unlock() }
        return latest
    }

    init(device: MTLDevice) {
        self.device = device
        super.init()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(unlocked),
            name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    /// A stream that was running when the screen locked keeps running through
    /// the unlock, and keeps re-aiming, but what it delivers is the lock screen
    /// rather than the desktop behind it — the session never finds its way back
    /// on its own. Only a fresh stream does.
    @objc private func unlocked() { drop() }

    /// Throw the stream away and fall back to plain glass, leaving `follow` to
    /// build another from scratch on the next frame.
    private func drop() {
        let dying = stream
        stream = nil
        starting = false
        aiming = false
        captured = .zero
        display = 0
        gate.lock()
        latest = nil
        held = nil
        mipped = []
        gate.unlock()
        Task { try? await dying?.stopCapture() }
    }

    /// Keep `orb` — its rect in screen coordinates — inside the captured region.
    ///
    /// Re-aiming is deliberately avoided while the orb is moving. A live stream
    /// takes a few frames to honour a new source rect, and during those frames
    /// the arriving pixels cover the old rect while the registration assumes the
    /// new one — which is the backdrop swimming under a drag. So we re-aim only
    /// once the orb is at rest, and only publish the new rect once the stream has
    /// confirmed it. Leaving the region mid-drag costs clamped edges instead,
    /// which is much easier to miss than the whole backdrop sliding.
    func follow(_ orb: CGRect) {
        let moving = orb != previous
        previous = orb
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(orb) }),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return }
        let moved = id.uint32Value != display
        guard moved || !captured.contains(orb) else { return }
        // Re-aiming is skipped mid-drag because a live stream takes a few frames
        // to honour a new source rect, and clamped edges are easier to miss than
        // the whole backdrop sliding. A change of display is the exception: the
        // registration is then pointing at a capture of a screen we have left, so
        // there is no good frame to wait for.
        guard !aiming, moved || !moving else { return }

        // A filter is bound to the display it was built against, so a new source
        // rect cannot walk an existing stream onto another monitor.
        if moved { drop() }

        display = id.uint32Value
        scale = screen.backingScaleFactor
        let want = orb.insetBy(dx: -padX, dy: -padY).intersection(screen.frame)
        // Screen coordinates count up from the bottom; SCStream's source rect
        // counts down from the display's top-left.
        source = CGRect(x: want.minX - screen.frame.minX,
                        y: screen.frame.maxY - want.maxY,
                        width: want.width, height: want.height)

        if let stream {
            aiming = true                 // set per branch: latching it before a
            Task {                        // branch that does nothing never clears
                try? await stream.updateConfiguration(configuration)
                await MainActor.run { self.captured = want; self.aiming = false }
            }
        } else if !starting {
            starting = true
            aiming = true
            Task {
                await start()
                await MainActor.run { self.captured = want; self.aiming = false }
            }
        }
    }

    private var configuration: SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.sourceRect = source
        c.width = Int(source.width * scale)    // the screen's own pixels; a backdrop needs no more
        c.height = Int(source.height * scale)
        c.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.showsCursor = false
        c.capturesAudio = false
        c.queueDepth = 3
        return c
    }

    private func start() async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
                  false, onScreenWindowsOnly: false),
              let screen = content.displays.first(where: { $0.displayID == display })
        else { return }

        // Excluding ourselves, or the capture would feed the orb its own image
        // and the refraction would recurse into a smear. The exclusion is also
        // why the cards draw their own glass: macOS suppresses this process's
        // glass materials for as long as a self-excluding capture is running.
        let us = content.applications.filter { $0.processID == getpid() }
        let stream = SCStream(filter: SCContentFilter(display: screen,
                                                     excludingApplications: us,
                                                     exceptingWindows: []),
                              configuration: configuration,
                              delegate: nil)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: frames)
            try await stream.startCapture()
            self.stream = stream
        } catch {
            NSLog("orb: no desktop capture (\(error.localizedDescription)); refraction off")
        }
    }

    /// A mipmapped copy of the frame, alternating between two textures so the
    /// one on screen is never the one being written.
    ///
    /// The card glass reads a lower level rather than taking dozens of taps at
    /// full resolution: a wide blur built from a handful of sharp samples prints
    /// its own sample pattern into the glass, which reads as pixelation. The orb
    /// samples level 0, which is the frame untouched.
    private func mipmapped(_ frame: MTLTexture) -> MTLTexture? {
        if mipped.first?.width != frame.width || mipped.first?.height != frame.height {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: frame.width, height: frame.height,
                mipmapped: true)
            d.usage = [.shaderRead, .renderTarget]
            d.storageMode = .private
            mipped = [device.makeTexture(descriptor: d), device.makeTexture(descriptor: d)].compactMap { $0 }
            guard mipped.count == 2 else { mipped = []; return nil }
        }
        next = (next + 1) % mipped.count
        let target = mipped[next]
        guard let buffer = blits?.makeCommandBuffer(),
              let blit = buffer.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: frame, sourceSlice: 0, sourceLevel: 0,
                  to: target, destinationSlice: 0, destinationLevel: 0,
                  sliceCount: 1, levelCount: 1)
        blit.generateMipmaps(for: target)
        blit.endEncoding()
        buffer.commit()
        return target
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard let cache, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        var made: CVMetalTexture?
        // Deliberately not the _srgb format: the shader passes untouched pixels
        // straight back out, so encoded in must equal encoded out.
        guard CVMetalTextureCacheCreateTextureFromImage(
                  kCFAllocatorDefault, cache, pixels, nil, .bgra8Unorm,
                  CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels),
                  0, &made) == kCVReturnSuccess,
              let made, let texture = CVMetalTextureGetTexture(made) else { return }

        let published = mipmapped(texture)
        gate.lock()
        held = published == nil ? made : nil   // only the CVPixelBuffer view needs holding
        latest = published ?? texture
        delivered &+= 1
        gate.unlock()

        // What the round trip through the compositor actually costs us. The
        // frame carries the host-clock time it was presented at, so this is the
        // real figure on this machine rather than an estimate.
        lag += CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()),
                                               CMSampleBufferGetPresentationTimeStamp(buffer)))
        lagged += 1
        if lagged == 120 {
            NSLog(String(format: "orb: capture lag %.1f ms", lag / 120 * 1000))
            lag = 0
            lagged = 0
        }
    }
}

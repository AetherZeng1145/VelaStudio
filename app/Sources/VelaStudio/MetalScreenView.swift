import AppKit
import Metal
import QuartzCore
import VelaCore

/// CAMetalLayer-backed device screen.
///
/// Falls back to the Core Graphics path when Metal is unavailable or when
/// `VELA_RENDER=coregraphics` is set, so a GPU regression can be isolated
/// without rebuilding.
final class MetalScreenView: NSView {
    var pixelSize: CGSize = CGSize(width: 336, height: 480)
    var onPointer: ((Int, Int, Bool) -> Void)?

    private var renderer: MetalFrameRenderer?
    private var texture: MTLTexture?
    private var metalLayer: CAMetalLayer?
    private let fallbackLayer = CALayer()
    private var useMetal = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        useMetal = ProcessInfo.processInfo.environment["VELA_RENDER"] != "coregraphics"
        if useMetal, let renderer = try? MetalFrameRenderer() {
            RenderMarker.record("metal: \(renderer.device.name)")
            self.renderer = renderer
            let layer = CAMetalLayer()
            layer.device = renderer.device
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = true
            layer.contentsGravity = .resize
            // Until the first frame is drawn the layer has no drawable; an
            // unset background shows leftover compositor pixels (the "花屏"
            // before the machine starts).
            layer.isOpaque = true
            layer.backgroundColor = NSColor.black.cgColor
            wantsLayer = true
            self.layer = layer
            metalLayer = layer
        } else {
            RenderMarker.record("coregraphics (fallback)")
            layer?.backgroundColor = NSColor.black.cgColor
            fallbackLayer.contentsGravity = .resize
            fallbackLayer.magnificationFilter = .nearest
            fallbackLayer.minificationFilter = .nearest
            layer?.addSublayer(fallbackLayer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        metalLayer?.frame = bounds
        metalLayer?.drawableSize = CGSize(width: bounds.width * (window?.backingScaleFactor ?? 2),
                                          height: bounds.height * (window?.backingScaleFactor ?? 2))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fallbackLayer.frame = bounds
        CATransaction.commit()
        texture = nil
    }

    func display(cgImage: CGImage?, pixels: [UInt8]?, width: Int, height: Int) {
        Latency.log("draw")
        guard useMetal, let renderer, let metalLayer else {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            fallbackLayer.contents = cgImage
            CATransaction.commit()
            return
        }

        guard let pixels, width > 0, height > 0 else {
            // Nothing to show yet (engine stopped, or no frame received):
            // paint black instead of leaving stale contents on screen.
            if let drawable = metalLayer.nextDrawable() {
                renderer.clear(in: drawable)
            }
            return
        }

        if texture?.width != width || texture?.height != height {
            texture = try? renderer.makeTexture(width: width, height: height)
        }
        guard let texture, let drawable = metalLayer.nextDrawable() else { return }
        renderer.upload(pixels, to: texture)
        renderer.draw(texture, in: drawable)
    }

    private func devicePoint(_ event: NSEvent) -> (Int, Int) {
        let point = convert(event.locationInWindow, from: nil)
        let x = point.x / max(bounds.width, 1) * pixelSize.width
        let y = (1 - point.y / max(bounds.height, 1)) * pixelSize.height
        return (Int(max(0, min(pixelSize.width - 1, x))),
                Int(max(0, min(pixelSize.height - 1, y))))
    }

    override func mouseDown(with event: NSEvent) { let p = devicePoint(event); onPointer?(p.0, p.1, true) }
    override func mouseDragged(with event: NSEvent) { let p = devicePoint(event); onPointer?(p.0, p.1, true) }
    override func mouseUp(with event: NSEvent) { let p = devicePoint(event); onPointer?(p.0, p.1, false) }
}

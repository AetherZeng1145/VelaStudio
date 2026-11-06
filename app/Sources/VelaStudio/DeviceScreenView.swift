import AppKit
import SwiftUI

/// Layer-backed view that presents the emulated panel and forwards pointer input.
struct DeviceScreenView: NSViewRepresentable {
    var frame: CGImage?
    var pixels: [UInt8]?
    var pixelSize: CGSize
    var onPointer: (Int, Int, Bool) -> Void

    func makeNSView(context: Context) -> MetalScreenView {
        let view = MetalScreenView()
        view.pixelSize = pixelSize
        view.onPointer = onPointer
        return view
    }

    func updateNSView(_ view: MetalScreenView, context: Context) {
        view.pixelSize = pixelSize
        view.onPointer = onPointer
        // A stale pixel buffer must never outlive its frame: without an image
        // the panel has to go black instead of showing the previous device.
        view.display(cgImage: frame,
                     pixels: frame == nil ? nil : pixels,
                     width: Int(pixelSize.width),
                     height: Int(pixelSize.height))
    }
}

final class ScreenNSView: NSView {
    var pixelSize: CGSize = CGSize(width: 336, height: 480)
    var onPointer: ((Int, Int, Bool) -> Void)?

    private let contentLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 28
        layer?.masksToBounds = true
        contentLayer.contentsGravity = .resize
        // The panel is a fixed 336x480 raster; nearest keeps glyph edges crisp
        // when the layer is scaled by an integer factor on Retina.
        contentLayer.magnificationFilter = .nearest
        contentLayer.minificationFilter = .nearest
        contentLayer.contentsScale = 2
        contentLayer.frame = bounds
        layer?.addSublayer(contentLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        contentLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    func display(_ image: CGImage?) {
        guard let image else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.contents = image
        CATransaction.commit()
    }

    private func devicePoint(_ event: NSEvent) -> (Int, Int) {
        let point = convert(event.locationInWindow, from: nil)
        let x = point.x / max(bounds.width, 1) * pixelSize.width
        let y = (1 - point.y / max(bounds.height, 1)) * pixelSize.height
        return (Int(max(0, min(pixelSize.width - 1, x))),
                Int(max(0, min(pixelSize.height - 1, y))))
    }

    override func mouseDown(with event: NSEvent) {
        let (x, y) = devicePoint(event)
        onPointer?(x, y, true)
    }

    override func mouseDragged(with event: NSEvent) {
        let (x, y) = devicePoint(event)
        onPointer?(x, y, true)
    }

    override func mouseUp(with event: NSEvent) {
        let (x, y) = devicePoint(event)
        onPointer?(x, y, false)
    }
}

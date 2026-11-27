import AppKit
import CoreImage
import Metal
import QuartzCore
import SwiftUI

/// Mouse and trackpad input on the preview, in top-left-origin view points.
struct PreviewInteractions {
    var scroll: (CGFloat) -> Void = { _ in }
    var magnify: (CGFloat, Bool) -> Void = { _, _ in }      // magnification delta, ended
    var drag: (CGSize, Bool) -> Void = { _, _ in }          // translation since mouse down, ended
    var click: (CGPoint) -> Void = { _ in }
    var doubleClick: (CGPoint) -> Void = { _ in }
}

/// A CAMetalLayer-backed view that draws CIImages as they arrive, off the main thread.
final class PreviewNSView: NSView, PreviewSink {
    weak var engine: CaptureEngine?
    var interactions = PreviewInteractions()

    private let metalLayer = CAMetalLayer()
    private let context: CIContext
    private let commandQueue: MTLCommandQueue?
    private let renderQueue = DispatchQueue(label: "camdeck.preview.render", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: CIImage?
    private var isRendering = false
    private var storedFill = false
    private var dragOrigin: NSPoint?
    private var isDragging = false

    init(engine: CaptureEngine) {
        self.engine = engine
        context = engine.context
        commandQueue = engine.metalDevice?.makeCommandQueue()
        super.init(frame: .zero)
        metalLayer.device = engine.metalDevice
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = false
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func makeBackingLayer() -> CALayer { metalLayer }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var fill: Bool {
        get { lock.withLock { storedFill } }
        set { lock.withLock { storedFill = newValue } }
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
    }

    // MARK: Rendering

    func display(_ image: CIImage) {
        lock.lock()
        pending = image
        let startLoop = !isRendering
        if startLoop { isRendering = true }
        lock.unlock()
        if startLoop { renderQueue.async { self.renderPending() } }
    }

    private func renderPending() {
        while true {
            lock.lock()
            guard let image = pending else {
                isRendering = false
                lock.unlock()
                return
            }
            pending = nil
            let fill = storedFill
            lock.unlock()
            autoreleasepool { render(image, fill: fill) }
        }
    }

    private func render(_ image: CIImage, fill: Bool) {
        guard image.extent.width > 0, let commandQueue, let drawable = metalLayer.nextDrawable(),
              let buffer = commandQueue.makeCommandBuffer() else { return }
        let width = CGFloat(drawable.texture.width), height = CGFloat(drawable.texture.height)
        let extent = image.extent
        let scale = fill ? max(width / extent.width, height / extent.height) : min(width / extent.width, height / extent.height)
        let placed = image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: (width - extent.width * scale) / 2, y: (height - extent.height * scale) / 2))
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        let composed = placed.cropped(to: canvas).composited(over: CIImage(color: .black).cropped(to: canvas))

        let destination = CIRenderDestination(width: Int(width), height: Int(height), pixelFormat: metalLayer.pixelFormat,
                                              commandBuffer: buffer) { drawable.texture }
        destination.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        _ = try? context.startTask(toRender: composed, to: destination)
        buffer.present(drawable)
        buffer.commit()
    }

    // MARK: Input

    private func topLeft(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x, y: bounds.height - point.y)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 40 : event.scrollingDeltaY
        if delta != 0 { interactions.scroll(delta) }
    }

    override func magnify(with event: NSEvent) {
        interactions.magnify(event.magnification, event.phase == .ended || event.phase == .cancelled)
    }

    override func mouseDown(with event: NSEvent) {
        dragOrigin = convert(event.locationInWindow, from: nil)
        isDragging = false
        if event.clickCount == 2 { interactions.doubleClick(topLeft(event)) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = dragOrigin else { return }
        let point = convert(event.locationInWindow, from: nil)
        let translation = CGSize(width: point.x - origin.x, height: origin.y - point.y)
        if !isDragging, hypot(translation.width, translation.height) < 4 { return }
        isDragging = true
        NSCursor.closedHand.set()
        interactions.drag(translation, false)
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragOrigin = nil
            isDragging = false
        }
        if isDragging {
            NSCursor.arrow.set()
            interactions.drag(.zero, true)
        } else if event.clickCount == 1 {
            interactions.click(topLeft(event))
        }
    }
}

struct PreviewSurface: NSViewRepresentable {
    let engine: CaptureEngine
    var fill: Bool
    var interactions = PreviewInteractions()

    func makeNSView(context: Context) -> PreviewNSView {
        let view = PreviewNSView(engine: engine)
        engine.addSink(view)
        return view
    }

    func updateNSView(_ view: PreviewNSView, context: Context) {
        view.fill = fill
        view.interactions = interactions
    }

    static func dismantleNSView(_ view: PreviewNSView, coordinator: ()) {
        view.engine?.removeSink(view)
    }
}

/// The rectangle the video occupies inside a view of `size`.
func videoRect(for content: CGSize, in size: CGSize, fill: Bool) -> CGRect {
    guard content.width > 0, content.height > 0, size.width > 0, size.height > 0 else { return CGRect(origin: .zero, size: size) }
    let scale = fill ? max(size.width / content.width, size.height / content.height) : min(size.width / content.width, size.height / content.height)
    let width = content.width * scale, height = content.height * scale
    return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
}

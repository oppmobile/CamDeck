import CoreGraphics
import CoreMediaIO
import CoreText
import CoreVideo
import Foundation
import IOKit.audio
import os.log

// "CamDeck Camera": a Core Media I/O camera extension with two streams.
//  - a sink stream that the CamDeck app pushes its processed frames into, and
//  - a source stream that video apps (Zoom, Teams, Meet, FaceTime…) read from.
// While CamDeck isn't sending frames, the source stream shows a placeholder card.

let log = Logger(subsystem: "app.camdeck.CamDeck.CameraExtension", category: "camera")

/// Shared with the CamDeck app (VirtualCamera.swift); keep in sync.
enum VirtualCameraID {
    static let device = UUID(uuidString: "B6FFE3FB-2570-437A-86C6-5953109AA107")!
    static let sourceStream = UUID(uuidString: "0E48210D-51F4-4B61-A732-2281FC0D4F3D")!
    static let sinkStream = UUID(uuidString: "D111FFFD-8DE6-41A0-B1CD-161D1ADB02E2")!
    /// Custom device property 'cdcs': "1" while a video app is streaming from the camera.
    static let consumerProperty = CMIOExtensionProperty(rawValue: "4cc_cdcs_glob_0000")
}

private let frameRate: Int32 = 30
private let frameDuration = CMTime(value: 1, timescale: frameRate)
private let dimensions = [
    CMVideoDimensions(width: 1920, height: 1080),
    CMVideoDimensions(width: 1280, height: 720),
    CMVideoDimensions(width: 640, height: 480),
]

private func hostTimeNanoseconds() -> UInt64 {
    UInt64(max(0, CMClockGetTime(CMClockGetHostTimeClock()).seconds) * Double(NSEC_PER_SEC))
}

// MARK: - Provider

final class ProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: DeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = DeviceSource(localizedName: "CamDeck Camera")
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            fatalError("Failed to add the CamDeck Camera device: \(error)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let result = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { result.manufacturer = "CamDeck" }
        return result
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

// MARK: - Device

final class DeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var source: StreamSource!
    private var sink: SinkSource!
    let formats: [CMIOExtensionStreamFormat]

    // Everything below is confined to `queue`.
    private let queue = DispatchQueue(label: "app.camdeck.camera.frames", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var isSourceRunning = false
    private var isSinkRunning = false
    private var lastLiveFrame: UInt64 = 0
    private var placeholder: (index: Int, buffer: CVPixelBuffer)?
    private var storedFormatIndex = 0

    init(localizedName: String) {
        formats = dimensions.map { size in
            var description: CMFormatDescription?
            CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA,
                                           width: size.width, height: size.height, extensions: nil,
                                           formatDescriptionOut: &description)
            return CMIOExtensionStreamFormat(formatDescription: description!, maxFrameDuration: frameDuration,
                                             minFrameDuration: frameDuration, validFrameDurations: nil)
        }
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName, deviceID: VirtualCameraID.device,
                                     legacyDeviceID: VirtualCameraID.device.uuidString, source: self)
        source = StreamSource(localizedName: "CamDeck Video", streamID: VirtualCameraID.sourceStream, device: self)
        sink = SinkSource(localizedName: "CamDeck Sink", streamID: VirtualCameraID.sinkStream, device: self)
        do {
            try device.addStream(source.stream)
            try device.addStream(sink.stream)
        } catch {
            fatalError("Failed to add CamDeck Camera streams: \(error)")
        }
    }

    var activeFormatIndex: Int {
        get { queue.sync { storedFormatIndex } }
        set { queue.async { self.storedFormatIndex = newValue } }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.deviceTransportType, .deviceModel, VirtualCameraID.consumerProperty]
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let result = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { result.transportType = kIOAudioDeviceTransportTypeVirtual }
        if properties.contains(.deviceModel) { result.model = "CamDeck Virtual Camera" }
        if properties.contains(VirtualCameraID.consumerProperty) {
            let running = queue.sync { isSourceRunning }
            result.setPropertyState(Self.consumerState(running), forProperty: VirtualCameraID.consumerProperty)
        }
        return result
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    private static func consumerState(_ running: Bool) -> CMIOExtensionPropertyState<AnyObject> {
        CMIOExtensionPropertyState(value: (running ? "1" : "0") as NSString)
    }

    private func publishConsumerState(_ running: Bool) {
        device.notifyPropertiesChanged([VirtualCameraID.consumerProperty: Self.consumerState(running)])
    }

    // MARK: Source stream (apps reading the camera)

    func sourceStarted() {
        queue.async { [self] in
            guard !self.isSourceRunning else { return }
            self.isSourceRunning = true
            log.info("A video app started streaming")
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: self.queue)
            timer.schedule(deadline: .now(), repeating: 1.0 / Double(frameRate), leeway: .milliseconds(3))
            timer.setEventHandler { [weak self] in self?.sendPlaceholderIfIdle() }
            timer.resume()
            self.timer = timer
            self.publishConsumerState(true)
        }
    }

    func sourceStopped() {
        queue.async {
            guard self.isSourceRunning else { return }
            self.isSourceRunning = false
            self.timer?.cancel()
            self.timer = nil
            log.info("Video apps stopped streaming")
            self.publishConsumerState(false)
        }
    }

    /// Fills gaps with the placeholder card so apps always receive frames.
    private func sendPlaceholderIfIdle() {
        let now = hostTimeNanoseconds()
        guard now &- lastLiveFrame > 500_000_000 else { return }
        let index = min(storedFormatIndex, dimensions.count - 1)
        if placeholder?.index != index, let buffer = PlaceholderCard.render(dimensions[index]) {
            placeholder = (index, buffer)
        }
        guard let buffer = placeholder?.buffer, let sample = Self.sampleBuffer(for: buffer, hostTime: now) else { return }
        source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: now)
    }

    private static func sampleBuffer(for pixelBuffer: CVPixelBuffer, hostTime: UInt64) -> CMSampleBuffer? {
        var format: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                           formatDescriptionOut: &format) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo(duration: frameDuration,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(hostTime), timescale: CMTimeScale(NSEC_PER_SEC)),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                 formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample
    }

    // MARK: Sink stream (CamDeck pushing frames)

    func sinkStarted(client: CMIOExtensionClient) {
        queue.async {
            self.isSinkRunning = true
            log.info("CamDeck connected to the sink")
            self.consume(from: client)
        }
    }

    func sinkStopped() {
        queue.async {
            self.isSinkRunning = false
            log.info("CamDeck disconnected from the sink")
        }
    }

    private func consume(from client: CMIOExtensionClient) {
        guard isSinkRunning else { return }
        sink.stream.consumeSampleBuffer(from: client) { [weak self] sample, sequence, _, _, _ in
            guard let self else { return }
            self.queue.async {
                guard let sample else {
                    // Nothing queued yet; ask again shortly instead of spinning.
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(5)) { self.consume(from: client) }
                    return
                }
                let now = hostTimeNanoseconds()
                self.lastLiveFrame = now
                if self.isSourceRunning {
                    self.source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: now)
                }
                self.sink.stream.notifyScheduledOutputChanged(
                    CMIOExtensionScheduledOutput(sequenceNumber: sequence, hostTimeInNanoseconds: now))
                self.consume(from: client)
            }
        }
    }
}

// MARK: - Streams

final class StreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private unowned let device: DeviceSource

    init(localizedName: String, streamID: UUID, device: DeviceSource) {
        self.device = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .source,
                                     clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { device.formats }

    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let result = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { result.activeFormatIndex = device.activeFormatIndex }
        if properties.contains(.streamFrameDuration) { result.frameDuration = frameDuration }
        return result
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let index = streamProperties.activeFormatIndex, device.formats.indices.contains(index) {
            device.activeFormatIndex = index
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }
    func startStream() throws { device.sourceStarted() }
    func stopStream() throws { device.sourceStopped() }
}

final class SinkSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private unowned let device: DeviceSource
    private var client: CMIOExtensionClient?

    init(localizedName: String, streamID: UUID, device: DeviceSource) {
        self.device = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .sink,
                                     clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { device.formats }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize,
         .streamSinkBuffersRequiredForStartup, .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let result = CMIOExtensionStreamProperties(dictionary: [:])
        // CamDeck renders at the size the video app picked, so mirror that format here.
        if properties.contains(.streamActiveFormatIndex) { result.activeFormatIndex = device.activeFormatIndex }
        if properties.contains(.streamFrameDuration) { result.frameDuration = frameDuration }
        if properties.contains(.streamSinkBufferQueueSize) { result.sinkBufferQueueSize = 4 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { result.sinkBuffersRequiredForStartup = 1 }
        return result
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        self.client = client
        return true
    }

    func startStream() throws {
        if let client { device.sinkStarted(client: client) }
    }

    func stopStream() throws { device.sinkStopped() }
}

// MARK: - Placeholder

/// The card apps see while CamDeck isn't sending video.
enum PlaceholderCard {
    static func render(_ size: CMVideoDimensions) -> CVPixelBuffer? {
        let width = Int(size.width), height = Int(size.height)
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let colors = [CGColor(srgbRed: 0.05, green: 0.07, blue: 0.16, alpha: 1), CGColor(srgbRed: 0.03, green: 0.22, blue: 0.32, alpha: 1)]
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: bounds.height), options: [])
        }

        // Lens mark.
        let unit = CGFloat(height) / 1080
        let center = CGPoint(x: bounds.midX, y: bounds.midY + 90 * unit)
        func circle(_ radius: CGFloat) -> CGRect { CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2) }
        context.setFillColor(CGColor(gray: 1, alpha: 0.92))
        context.fillEllipse(in: circle(92 * unit))
        context.setFillColor(CGColor(srgbRed: 0.07, green: 0.10, blue: 0.22, alpha: 1))
        context.fillEllipse(in: circle(72 * unit))
        context.setFillColor(CGColor(srgbRed: 0.25, green: 0.65, blue: 0.95, alpha: 1))
        context.fillEllipse(in: circle(44 * unit))

        drawText("CamDeck Camera", size: 64 * unit, weight: true, y: center.y - 170 * unit, in: context, width: bounds.width,
                 color: CGColor(gray: 1, alpha: 1))
        drawText("Open CamDeck to start the video", size: 34 * unit, weight: false, y: center.y - 230 * unit, in: context,
                 width: bounds.width, color: CGColor(gray: 1, alpha: 0.65))
        return buffer
    }

    private static func drawText(_ text: String, size: CGFloat, weight: Bool, y: CGFloat, in context: CGContext, width: CGFloat, color: CGColor) {
        let font = CTFontCreateUIFontForLanguage(weight ? .emphasizedSystem : .system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let lineWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
        context.textPosition = CGPoint(x: (width - CGFloat(lineWidth)) / 2, y: y)
        CTLineDraw(line, context)
    }
}

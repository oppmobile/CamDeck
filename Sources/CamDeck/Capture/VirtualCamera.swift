import AVFoundation
import AppKit
import CoreImage
import CoreMediaIO
import Foundation
import Observation
import SystemExtensions

/// Identifiers shared with the camera extension (CameraExtension/CameraProvider.swift); keep in sync.
enum VirtualCameraID {
    static let deviceUID = "B6FFE3FB-2570-437A-86C6-5953109AA107"
    static let deviceName = "CamDeck Camera"
    static let model = "CamDeck Virtual Camera"
    static let extensionBundleID = "app.camdeck.CamDeck.CameraExtension"
    static let sinkStreamName = "CamDeck Sink"
    static let sourceStreamName = "CamDeck Video"
    /// Custom device property 'cdcs': "1" while a video app streams from CamDeck Camera.
    static let consumerSelector = fourCC("cdcs")

    /// Whether an AVFoundation device is CamDeck's own virtual camera (never capture from it: it would loop).
    static func matches(_ device: AVCaptureDevice) -> Bool {
        device.uniqueID.caseInsensitiveCompare(deviceUID) == .orderedSame || device.modelID == model
            || (device.localizedName == deviceName && device.manufacturer == "CamDeck")
    }

    static func fourCC(_ code: String) -> UInt32 { code.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }
}

/// The CamDeck end of the virtual camera: finds the extension's device through the
/// Core Media I/O C API, pushes processed frames into its sink stream, and reads
/// whether a video app is watching. `send` runs on the capture queue; everything else
/// on one serial queue owned by VirtualCameraManager.
final class VirtualCameraFeed {
    private let context: CIContext
    private let lock = NSLock()
    private var simpleQueue: CMSimpleQueue?
    private var targetSize = CGSize(width: 1920, height: 1080)

    // Discovery state (manager queue).
    private(set) var deviceID: CMIOObjectID = 0
    private var sinkStreamID: CMIOStreamID = 0
    private var sourceStreamID: CMIOStreamID = 0
    private(set) var isSinkRunning = false

    // Capture queue only.
    private var pool: CVPixelBufferPool?
    private var poolSize: CGSize = .zero

    init(context: CIContext) { self.context = context }

    // MARK: Discovery

    /// Locates CamDeck Camera's device and streams. Returns false while the extension isn't installed.
    func locate() -> Bool {
        if deviceID != 0, stringProperty(deviceID, CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)) != nil { return true }
        deviceID = 0
        sinkStreamID = 0
        sourceStreamID = 0
        isSinkRunning = false
        for device in objectList(CMIOObjectID(kCMIOObjectSystemObject), CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices)) {
            let uid = stringProperty(device, CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID))
            let name = stringProperty(device, CMIOObjectPropertySelector(kCMIOObjectPropertyName))
            guard uid?.caseInsensitiveCompare(VirtualCameraID.deviceUID) == .orderedSame || name == VirtualCameraID.deviceName else { continue }
            let streams = objectList(device, CMIOObjectPropertySelector(kCMIODevicePropertyStreams))
            for stream in streams {
                let streamName = stringProperty(stream, CMIOObjectPropertySelector(kCMIOObjectPropertyName))
                // Direction 1 is an input stream (frames flowing to apps), 0 an output (our sink).
                let direction = uint32Property(stream, CMIOObjectPropertySelector(kCMIOStreamPropertyDirection))
                if streamName == VirtualCameraID.sinkStreamName || (streamName == nil && direction == 0) { sinkStreamID = stream }
                if streamName == VirtualCameraID.sourceStreamName || (streamName == nil && direction == 1) { sourceStreamID = stream }
            }
            if sinkStreamID == 0, streams.count == 2 { sinkStreamID = streams[1] }
            if sourceStreamID == 0, let first = streams.first { sourceStreamID = first }
            deviceID = device
            return sinkStreamID != 0
        }
        return false
    }

    /// True while a video app is streaming from CamDeck Camera.
    func readConsumerActive() -> Bool {
        guard deviceID != 0 else { return false }
        return stringProperty(deviceID, VirtualCameraID.consumerSelector) == "1"
    }

    /// The format the video app selected (CamDeck renders to exactly this size).
    func readRequestedSize() -> CGSize? {
        guard sourceStreamID != 0 else { return nil }
        var address = Self.address(CMIOObjectPropertySelector(kCMIOStreamPropertyFormatDescription))
        var value: Unmanaged<CMFormatDescription>?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) {
            CMIOObjectGetPropertyData(sourceStreamID, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CMFormatDescription>?>.size), &used, $0)
        }
        guard status == noErr, let description = value?.takeRetainedValue() else { return nil }
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        return CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
    }

    // MARK: Sink

    func startSink() -> Bool {
        guard deviceID != 0, sinkStreamID != 0, !isSinkRunning else { return isSinkRunning }
        var queue: Unmanaged<CMSimpleQueue>?
        guard CMIOStreamCopyBufferQueue(sinkStreamID, { _, _, _ in }, nil, &queue) == noErr, let queue else { return false }
        lock.withLock { simpleQueue = queue.takeRetainedValue() }
        guard CMIODeviceStartStream(deviceID, sinkStreamID) == noErr else {
            lock.withLock { simpleQueue = nil }
            return false
        }
        isSinkRunning = true
        return true
    }

    func stopSink() {
        guard isSinkRunning else { return }
        CMIODeviceStopStream(deviceID, sinkStreamID)
        lock.withLock { simpleQueue = nil }
        isSinkRunning = false
    }

    func setTargetSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        lock.withLock { targetSize = size }
    }

    // MARK: Frames (capture queue)

    /// Renders a processed frame at the size the video app asked for and queues it for the extension.
    /// `fit` letterboxes instead of cropping, for frames framed to a different aspect ratio on purpose.
    func send(_ image: CIImage, fit: Bool) {
        let (queue, size) = lock.withLock { (simpleQueue, targetSize) }
        guard let queue, image.extent.width > 0 else { return }
        // Drop the frame rather than build latency when the extension falls behind.
        guard CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { return }

        if pool == nil || poolSize != size {
            var newPool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ] as CFDictionary, &newPool)
            pool = newPool
            poolSize = size
        }
        var pixelBuffer: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return }
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        context.render(Self.place(image, in: size, fit: fit), to: pixelBuffer, bounds: CGRect(origin: .zero, size: size),
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))

        var format: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                           formatDescriptionOut: &format) == noErr, let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        let element = Unmanaged.passRetained(sample).toOpaque()
        if CMSimpleQueueEnqueue(queue, element: element) != noErr {
            Unmanaged<CMSampleBuffer>.fromOpaque(element).release()
        }
    }

    static func place(_ image: CIImage, in size: CGSize, fit: Bool) -> CIImage {
        let extent = image.extent
        let scale = fit ? min(size.width / extent.width, size.height / extent.height)
                        : max(size.width / extent.width, size.height / extent.height)
        var placed = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        placed = scale < 0.99
            ? placed.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
            : placed.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        placed = placed.transformed(by: CGAffineTransform(translationX: (size.width - extent.width * scale) / 2,
                                                          y: (size.height - extent.height * scale) / 2))
        let canvas = CGRect(origin: .zero, size: size)
        return placed.cropped(to: canvas).composited(over: CIImage(color: .black).cropped(to: canvas))
    }

    // MARK: Core Media I/O property helpers

    private static func address(_ selector: CMIOObjectPropertySelector) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: selector,
                                  mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private func objectList(_ object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> [CMIOObjectID] {
        var address = Self.address(selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size))
    }

    /// Reads a CFType property as text. Custom extension properties come back as CFString,
    /// but check the type rather than trust it.
    private func stringProperty(_ object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> String? {
        var address = Self.address(selector)
        var value: Unmanaged<CFTypeRef>?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) {
            CMIOObjectGetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CFTypeRef>?>.size), &used, $0)
        }
        guard status == noErr, let object = value?.takeRetainedValue() else { return nil }
        switch CFGetTypeID(object) {
        case CFStringGetTypeID(): return (object as! CFString) as String
        case CFNumberGetTypeID(): return (object as! NSNumber).stringValue
        case CFDataGetTypeID(): return String(data: object as! Data, encoding: .utf8)
        default: return nil
        }
    }

    private func uint32Property(_ object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> UInt32? {
        var address = Self.address(selector)
        var value: UInt32 = 0
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &value) == noErr else { return nil }
        return value
    }
}

/// Installs the camera extension and tracks whether a video app is using it.
@Observable
final class VirtualCameraManager {
    enum InstallState: Equatable {
        case unknown, notInstalled, installing, needsApproval, installed, needsReboot
        case wrongLocation
        case failed(String)
    }

    private(set) var installState: InstallState = .unknown
    /// CamDeck Camera is visible to Core Media I/O (installed, enabled and running).
    private(set) var isAvailable = false
    /// A video app is streaming from CamDeck Camera right now.
    private(set) var isConsumerActive = false
    /// CamDeck is connected to the extension and sending frames.
    private(set) var isSending = false
    /// The size the video app selected.
    private(set) var requestedSize: CGSize = .zero
    /// Installed, but this process can't see the device: macOS only shows a newly
    /// enabled camera extension to apps launched after it was enabled.
    private(set) var needsRelaunch = false

    @ObservationIgnored let feed: VirtualCameraFeed
    @ObservationIgnored var onConsumerChange: ((Bool) -> Void)?
    @ObservationIgnored private let queue = DispatchQueue(label: "camdeck.virtual-camera", qos: .userInitiated)
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var missingSince: Date?
    /// OSSystemExtensionRequest holds its delegate weakly.
    @ObservationIgnored private var requestDelegates: [RequestDelegate] = []

    init(context: CIContext) {
        feed = VirtualCameraFeed(context: context)
    }

    var isInApplicationsFolder: Bool {
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        return path.hasPrefix("/Applications/") || path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.path + "/Applications/")
    }

    var hasExtensionInBundle: Bool {
        let folder = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).contains { $0.hasSuffix(".systemextension") }
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in self?.poll() }
        poll()
        refreshInstallState()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        queue.async { self.feed.stopSink() }
    }

    private func poll() {
        queue.async {
            let available = self.feed.locate()
            let active = available && self.feed.readConsumerActive()
            if active {
                if let size = self.feed.readRequestedSize() { self.feed.setTargetSize(size) }
                _ = self.feed.startSink()
            } else {
                self.feed.stopSink()
            }
            let size = active ? (self.feed.readRequestedSize() ?? .zero) : .zero
            let sending = self.feed.isSinkRunning
            DispatchQueue.main.async {
                if self.isAvailable != available {
                    self.isAvailable = available
                    if available, self.installState != .installed { self.installState = .installed }
                }
                if self.requestedSize != size { self.requestedSize = size }
                if self.isSending != sending { self.isSending = sending }
                if self.installState == .installed, !available {
                    let since = self.missingSince ?? Date()
                    self.missingSince = since
                    if Date().timeIntervalSince(since) > 4, !self.needsRelaunch { self.needsRelaunch = true }
                } else {
                    self.missingSince = nil
                    if self.needsRelaunch { self.needsRelaunch = false }
                }
                if self.isConsumerActive != active {
                    self.isConsumerActive = active
                    self.onConsumerChange?(active)
                }
            }
        }
    }

    // MARK: Installation

    func install() {
        guard hasExtensionInBundle else {
            installState = .failed("This build doesn't include the camera extension. Build it with scripts/build-app.sh and a development team.")
            return
        }
        guard isInApplicationsFolder else {
            installState = .wrongLocation
            return
        }
        installState = .installing
        submit(.activationRequest(forExtensionWithIdentifier: VirtualCameraID.extensionBundleID, queue: .main), kind: .activate)
    }

    func uninstall() {
        installState = .installing
        submit(.deactivationRequest(forExtensionWithIdentifier: VirtualCameraID.extensionBundleID, queue: .main), kind: .deactivate)
    }

    /// Asks the system whether the extension is already installed (no UI).
    func refreshInstallState() {
        guard hasExtensionInBundle else {
            if !isAvailable { installState = .notInstalled }
            return
        }
        submit(.propertiesRequest(forExtensionWithIdentifier: VirtualCameraID.extensionBundleID, queue: .main), kind: .properties)
    }

    /// Quits and reopens CamDeck so it picks up the newly enabled camera extension.
    func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }

    func openSystemSettings() {
        let urls = ["x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
                    "x-apple.systempreferences:com.apple.preference.security?General"]
        for string in urls {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }

    fileprivate enum RequestKind { case activate, deactivate, properties }

    private func submit(_ request: OSSystemExtensionRequest, kind: RequestKind) {
        let delegate = RequestDelegate(manager: self, kind: kind)
        requestDelegates.append(delegate)
        request.delegate = delegate
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    fileprivate func finished(_ delegate: RequestDelegate, result: Result<OSSystemExtensionRequest.Result, Error>) {
        requestDelegates.removeAll { $0 === delegate }
        switch (delegate.kind, result) {
        case (.properties, .success):
            break // handled by foundProperties
        case (.deactivate, .success):
            installState = .notInstalled
        case (_, .success(.willCompleteAfterReboot)):
            installState = .needsReboot
        case (.activate, .success):
            installState = .installed
        case (let kind, .failure(let error)):
            let nsError = error as NSError
            let code = nsError.domain == OSSystemExtensionErrorDomain ? OSSystemExtensionError.Code(rawValue: nsError.code) : nil
            switch code {
            case .extensionNotFound?:
                installState = isAvailable ? .installed : .notInstalled
            case .unsupportedParentBundleLocation?:
                installState = .wrongLocation
            case .missingEntitlement?, .codeSignatureInvalid?, .validationFailed?:
                installState = .failed("This copy of CamDeck isn't signed for system extensions. Rebuild it with scripts/build-app.sh.")
            case .requestCanceled?, .requestSuperseded?:
                installState = isAvailable ? .installed : .notInstalled
            default:
                installState = kind == .properties && isAvailable ? .installed : .failed(error.localizedDescription)
            }
        }
        poll()
    }

    fileprivate func found(_ properties: [OSSystemExtensionProperties]) {
        if properties.contains(where: { $0.isAwaitingUserApproval }) {
            installState = .needsApproval
        } else if properties.contains(where: { $0.isEnabled && !$0.isUninstalling }) {
            installState = .installed
        } else {
            installState = isAvailable ? .installed : .notInstalled
        }
    }

    fileprivate func markNeedsApproval() { installState = .needsApproval }

    fileprivate final class RequestDelegate: NSObject, OSSystemExtensionRequestDelegate {
        private weak var manager: VirtualCameraManager?
        let kind: RequestKind

        init(manager: VirtualCameraManager, kind: RequestKind) {
            self.manager = manager
            self.kind = kind
        }

        func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                     withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
            .replace
        }

        func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
            manager?.markNeedsApproval()
        }

        func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
            manager?.finished(self, result: .success(result))
        }

        func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
            manager?.finished(self, result: .failure(error))
        }

        func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
            manager?.found(properties)
        }
    }
}

import AVFoundation
import AppKit
import CamDeckKit
import CoreImage
import Metal
import Observation

/// Capture state the UI observes. Only mutated on the main thread.
@Observable
final class CaptureStatus {
    var isRunning = false
    var error: String?
    var measuredFPS: Double = 0
    var droppedFrames = 0
    var bufferSize: CGSize = .zero
    var geometry: FrameGeometry = .zero
    var histogram: Histogram = .empty
    var isRecording = false
    var recordingStarted: Date?
    var recordingHasAudio = false
    var lowLightSupported = false
    var lowLightEnabled = false
    var lowLightAutomatic = true
}

protocol PreviewSink: AnyObject {
    func display(_ image: CIImage)
}

enum LowLightMode: String, CaseIterable, Identifiable {
    case automatic, on, off
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

/// Runs the AVCaptureSession, pushes every frame through the FrameProcessor, and
/// fans the result out to previews, the recorder and snapshot requests.
final class CaptureEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let status = CaptureStatus()
    let processor = FrameProcessor()
    let metalDevice: MTLDevice?
    let context: CIContext

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "camdeck.capture.session")
    private let videoQueue = DispatchQueue(label: "camdeck.capture.video", qos: .userInteractive)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()

    // Session queue only.
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var configuration: String?

    // Video queue only.
    private let analyzer: FrameAnalyzer
    private var frameTimes: [CFTimeInterval] = []
    private var droppedCount = 0
    private var lastPublish: CFTimeInterval = 0
    private var lastHistogram: CFTimeInterval = 0
    private var lastGeometry = FrameGeometry.zero
    private var recorder: Recorder?
    private var pendingRecording: RecordingRequest?
    private var pendingSnapshot: SnapshotRequest?
    private var pendingAnalysis: ((SIMD3<Float>?, Histogram?) -> Void)?

    /// Receives every processed frame for CamDeck Camera; it drops them while no video app is watching.
    var virtualFeed: VirtualCameraFeed?

    // Lock-protected, shared with the main thread.
    private let lock = NSLock()
    private let sinks = NSHashTable<AnyObject>.weakObjects()
    private var storedOverlay = OverlayOptions()
    private var storedHistogramEnabled = true

    private struct RecordingRequest {
        let url: URL
        let codec: AVVideoCodecType
        let audioSettings: [String: Any]?
        let completion: (Error?) -> Void
    }

    struct SnapshotRequest {
        let format: SnapshotFormat
        let url: URL
        let copyToClipboard: Bool
        let completion: (Result<URL, Error>) -> Void
    }

    override init() {
        let device = MTLCreateSystemDefaultDevice()
        metalDevice = device
        context = device.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false, .name: "CamDeck"]) }
            ?? CIContext(options: [.cacheIntermediates: false])
        analyzer = FrameAnalyzer(context: context)
        super.init()
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        audioOutput.setSampleBufferDelegate(self, queue: videoQueue)

        NotificationCenter.default.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.status.error = error?.localizedDescription ?? "The camera stopped unexpectedly."
            self?.status.isRunning = false
            self?.sessionQueue.async { self?.configuration = nil }
        }
    }

    var overlayOptions: OverlayOptions {
        get { lock.withLock { storedOverlay } }
        set { lock.withLock { storedOverlay = newValue } }
    }

    var histogramEnabled: Bool {
        get { lock.withLock { storedHistogramEnabled } }
        set { lock.withLock { storedHistogramEnabled = newValue } }
    }

    func addSink(_ sink: PreviewSink) { lock.withLock { sinks.add(sink) } }
    func removeSink(_ sink: PreviewSink) { lock.withLock { sinks.remove(sink) } }

    // MARK: Session

    func start(device: AVCaptureDevice, format: AVCaptureDevice.Format?, frameRate: Double?, restart: Bool = false) {
        sessionQueue.async { self.configure(device: device, format: format, frameRate: frameRate, restart: restart) }
    }

    func stop() {
        stopRecording()
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
            self.configuration = nil
            DispatchQueue.main.async {
                self.status.isRunning = false
                self.status.measuredFPS = 0
            }
        }
    }

    private func configure(device: AVCaptureDevice, format: AVCaptureDevice.Format?, frameRate: Double?, restart: Bool) {
        let signature = "\(ObjectIdentifier(device).hashValue)|\(format.map { ObjectIdentifier($0).hashValue } ?? 0)|\(frameRate ?? 0)"
        if !restart, signature == configuration, session.isRunning { return }

        session.beginConfiguration()
        if videoInput?.device !== device {
            if let old = videoInput {
                session.removeInput(old)
                videoInput = nil
            }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw CaptureError("CamDeck can't use \(device.localizedName) right now.") }
                session.addInput(input)
                videoInput = input
            } catch {
                session.commitConfiguration()
                DispatchQueue.main.async {
                    self.status.error = error.localizedDescription
                    self.status.isRunning = false
                }
                return
            }
        }
        if !session.outputs.contains(videoOutput), session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]

        do {
            try device.lockForConfiguration()
            if let format, device.formats.contains(format), device.activeFormat != format { device.activeFormat = format }
            if let frameRate, let range = device.activeFormat.videoSupportedFrameRateRanges.first(where: {
                $0.minFrameRate - 0.01 <= frameRate && frameRate <= $0.maxFrameRate + 0.01
            }) {
                let duration = Self.frameDuration(frameRate, in: range)
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
            device.unlockForConfiguration()
        } catch {
            // Another app holds the configuration lock; keep the device's current format.
        }
        session.commitConfiguration()
        configuration = signature
        if !session.isRunning { session.startRunning() }

        let running = session.isRunning
        var lowLight = (supported: false, enabled: false, automatic: true)
        if #available(macOS 27.0, *), let connection = videoOutput.connection(with: .video) {
            lowLight = (connection.isLowLightVideoNoiseReductionSupported, connection.isLowLightVideoNoiseReductionEnabled,
                        connection.automaticallyEnablesLowLightVideoNoiseReduction)
        }
        videoQueue.async {
            self.frameTimes.removeAll()
            self.droppedCount = 0
        }
        DispatchQueue.main.async {
            self.status.isRunning = running
            self.status.error = running ? nil : "The camera didn't start. Another app may be using it exclusively."
            self.status.droppedFrames = 0
            self.status.lowLightSupported = lowLight.supported
            self.status.lowLightEnabled = lowLight.enabled
            self.status.lowLightAutomatic = lowLight.automatic
        }
    }

    private static func frameDuration(_ rate: Double, in range: AVFrameRateRange) -> CMTime {
        if abs(rate - range.maxFrameRate) < 0.01 { return range.minFrameDuration }
        if abs(rate - range.minFrameRate) < 0.01 { return range.maxFrameDuration }
        return CMTime(value: 1000, timescale: CMTimeScale((rate * 1000).rounded()))
    }

    func setLowLightNoiseReduction(_ mode: LowLightMode) {
        sessionQueue.async {
            guard #available(macOS 27.0, *), let connection = self.videoOutput.connection(with: .video),
                  connection.isLowLightVideoNoiseReductionSupported else { return }
            switch mode {
            case .automatic:
                connection.automaticallyEnablesLowLightVideoNoiseReduction = true
            case .on, .off:
                connection.automaticallyEnablesLowLightVideoNoiseReduction = false
                connection.isLowLightVideoNoiseReductionEnabled = mode == .on
            }
            let state = (connection.isLowLightVideoNoiseReductionEnabled, connection.automaticallyEnablesLowLightVideoNoiseReduction)
            DispatchQueue.main.async {
                self.status.lowLightEnabled = state.0
                self.status.lowLightAutomatic = state.1
            }
        }
    }

    // MARK: Snapshots, analysis, recording

    func takeSnapshot(_ request: SnapshotRequest) {
        videoQueue.async { self.pendingSnapshot = request }
    }

    func analyzeNextFrame(_ completion: @escaping (SIMD3<Float>?, Histogram?) -> Void) {
        videoQueue.async { self.pendingAnalysis = completion }
    }

    func startRecording(url: URL, codec: AVVideoCodecType, microphone: AVCaptureDevice?, completion: @escaping (Error?) -> Void) {
        sessionQueue.async {
            var audioSettings: [String: Any]?
            if let microphone {
                self.session.beginConfiguration()
                if let input = try? AVCaptureDeviceInput(device: microphone), self.session.canAddInput(input) {
                    self.session.addInput(input)
                    self.audioInput = input
                }
                if !self.session.outputs.contains(self.audioOutput), self.session.canAddOutput(self.audioOutput) {
                    self.session.addOutput(self.audioOutput)
                }
                self.session.commitConfiguration()
                if self.audioInput != nil {
                    audioSettings = self.audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov)
                        ?? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000]
                }
            }
            let request = RecordingRequest(url: url, codec: codec, audioSettings: audioSettings, completion: completion)
            self.videoQueue.async { self.pendingRecording = request }
            DispatchQueue.main.async {
                self.status.isRecording = true
                self.status.recordingStarted = Date()
                self.status.recordingHasAudio = audioSettings != nil
            }
        }
    }

    func stopRecording(completion: ((Result<URL, Error>) -> Void)? = nil) {
        videoQueue.async {
            self.pendingRecording = nil
            guard let recorder = self.recorder else {
                DispatchQueue.main.async {
                    self.status.isRecording = false
                    self.status.recordingStarted = nil
                }
                self.sessionQueue.async { self.removeAudio() }
                return
            }
            self.recorder = nil
            recorder.finish { result in
                DispatchQueue.main.async {
                    self.status.isRecording = false
                    self.status.recordingStarted = nil
                    completion?(result)
                }
                self.sessionQueue.async { self.removeAudio() }
            }
        }
    }

    private func removeAudio() {
        session.beginConfiguration()
        if let audioInput { session.removeInput(audioInput) }
        audioInput = nil
        if session.outputs.contains(audioOutput) { session.removeOutput(audioOutput) }
        session.commitConfiguration()
    }

    // MARK: Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            recorder?.appendAudio(sampleBuffer)
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()
        let (image, geometry) = processor.process(CIImage(cvPixelBuffer: pixelBuffer))
        let (overlay, histogramEnabled) = lock.withLock { (storedOverlay, storedHistogramEnabled) }
        deliver(overlay.isActive ? FrameProcessor.overlay(image, options: overlay) : image)
        // Crop to the app's format unless the user framed to a specific aspect ratio, which is letterboxed instead.
        virtualFeed?.send(image, fit: processor.settings.aspect != .native)

        frameTimes.append(now)
        while let first = frameTimes.first, now - first > 1.5 { frameTimes.removeFirst() }
        let fps = frameTimes.count > 1 ? Double(frameTimes.count - 1) / max(0.001, frameTimes.last! - frameTimes.first!) : 0

        if let request = pendingRecording {
            pendingRecording = nil
            do {
                recorder = try Recorder(url: request.url, size: geometry.outputSize, frameRate: fps > 1 ? fps : 30,
                                        codec: request.codec, audioSettings: request.audioSettings, context: context)
                DispatchQueue.main.async { request.completion(nil) }
            } catch {
                DispatchQueue.main.async {
                    self.status.isRecording = false
                    request.completion(error)
                }
            }
        }
        recorder?.appendVideo(image, at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))

        if let request = pendingSnapshot {
            pendingSnapshot = nil
            writeSnapshot(image, request)
        }
        if let analysis = pendingAnalysis {
            pendingAnalysis = nil
            let average = analyzer.averageColor(of: image)
            let histogram = analyzer.histogram(of: image)
            DispatchQueue.main.async { analysis(average, histogram) }
        }

        var histogram: Histogram?
        if histogramEnabled, now - lastHistogram > 0.2 {
            lastHistogram = now
            histogram = analyzer.histogram(of: image)
        }
        let geometryChanged = geometry != lastGeometry
        guard now - lastPublish > 0.5 || histogram != nil || geometryChanged else { return }
        lastPublish = now
        lastGeometry = geometry
        let bufferSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        let dropped = droppedCount
        DispatchQueue.main.async { [status] in
            if abs(status.measuredFPS - fps) > 0.05 { status.measuredFPS = fps }
            if status.bufferSize != bufferSize { status.bufferSize = bufferSize }
            if status.geometry != geometry { status.geometry = geometry }
            if status.droppedFrames != dropped { status.droppedFrames = dropped }
            if let histogram { status.histogram = histogram }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput { droppedCount += 1 }
    }

    private func deliver(_ image: CIImage) {
        let targets = lock.withLock { sinks.allObjects }
        for case let sink as PreviewSink in targets { sink.display(image) }
    }

    private func writeSnapshot(_ image: CIImage, _ request: SnapshotRequest) {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let data: Data? = switch request.format {
        case .png: context.pngRepresentation(of: image, format: .RGBA8, colorSpace: colorSpace)
        case .jpeg: context.jpegRepresentation(of: image, colorSpace: colorSpace, options: [quality: 0.92])
        case .heic: context.heifRepresentation(of: image, format: .RGBA8, colorSpace: colorSpace, options: [quality: 0.9])
        }
        let cgImage = request.copyToClipboard ? context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace) : nil
        let result: Result<URL, Error>
        do {
            guard let data else { throw CaptureError("The snapshot couldn't be encoded.") }
            try FileManager.default.createDirectory(at: request.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: request.url, options: .atomic)
            result = .success(request.url)
        } catch {
            result = .failure(error)
        }
        DispatchQueue.main.async {
            if let cgImage {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))])
            }
            request.completion(result)
        }
    }
}

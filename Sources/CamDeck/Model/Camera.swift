import AVFoundation
import CamDeckKit
import Foundation
import Observation

/// One capture format (resolution + pixel format) and the frame rates it supports.
struct CameraFormat: Identifiable, Hashable {
    let id: Int
    let format: AVCaptureDevice.Format
    let width: Int
    let height: Int
    let pixelFormat: String
    let frameRates: [Double]
    let frameRateRanges: [ClosedRange<Double>]

    init(id: Int, format: AVCaptureDevice.Format) {
        self.id = id
        self.format = format
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        width = Int(dimensions.width)
        height = Int(dimensions.height)
        pixelFormat = FourCC.string(CMFormatDescriptionGetMediaSubType(format.formatDescription))
        frameRateRanges = format.videoSupportedFrameRateRanges.map { $0.minFrameRate...$0.maxFrameRate }
        var rates = Set<Double>()
        for range in frameRateRanges {
            rates.insert((range.upperBound * 100).rounded() / 100)
            for common in [120.0, 60, 50, 30, 25, 24, 20, 15, 10, 5] where range.contains(common) { rates.insert(common) }
        }
        frameRates = rates.sorted(by: >)
    }

    var maxFrameRate: Double { frameRates.first ?? 0 }
    var size: CGSize { CGSize(width: width, height: height) }
    var resolutionKey: String { "\(width)x\(height)" }
    var resolutionLabel: String { "\(width) × \(height)" }
    var megapixels: Double { Double(width * height) / 1_000_000 }
    var aspectLabel: String { Self.aspectLabel(width, height) }

    var nickname: String? {
        switch (width, height) {
        case (7680, 4320): "8K"
        case (3840, 2160): "4K UHD"
        case (4096, 2160): "DCI 4K"
        case (2560, 1440): "QHD 1440p"
        case (1920, 1080): "Full HD 1080p"
        case (1280, 720): "HD 720p"
        case (960, 540): "qHD 540p"
        case (640, 480): "VGA"
        case (320, 240): "QVGA"
        case (800, 600): "SVGA"
        case (1024, 768): "XGA"
        case (1280, 960): "SXGA−"
        case (1600, 1200): "UXGA"
        case (2592, 1944): "5 MP"
        case (1080, 1920): "Portrait 1080p"
        default: nil
        }
    }

    var pixelFormatName: String {
        switch pixelFormat {
        case "420v": "YUV 4:2:0"
        case "420f": "YUV 4:2:0 full range"
        case "x420": "10-bit YUV 4:2:0"
        case "yuvs", "2vuy": "YUV 4:2:2 (uncompressed)"
        case "dmb1", "jpeg": "Motion JPEG"
        case "avc1": "H.264"
        case "hvc1", "hev1": "HEVC"
        case "BGRA": "BGRA"
        default: pixelFormat
        }
    }

    /// The exact frame duration to request for a frame rate, if this format supports it.
    func frameRange(containing rate: Double) -> ClosedRange<Double>? {
        frameRateRanges.first { $0.lowerBound - 0.01 <= rate && rate <= $0.upperBound + 0.01 }
    }

    var supportedEffects: [String] {
        var effects: [String] = []
        if format.isCenterStageSupported { effects.append("Center Stage") }
        if format.isPortraitEffectSupported { effects.append("Portrait") }
        if format.isStudioLightSupported { effects.append("Studio Light") }
        if format.reactionEffectsSupported { effects.append("Reactions") }
        if #available(macOS 15.0, *), format.isBackgroundReplacementSupported { effects.append("Backgrounds") }
        return effects
    }

    static func aspectLabel(_ width: Int, _ height: Int) -> String {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let divisor = max(1, gcd(width, height))
        let label = "\(width / divisor):\(height / divisor)"
        let known = ["16:9", "4:3", "1:1", "9:16", "3:4", "16:10", "21:9", "5:4", "3:2"]
        return known.contains(label) ? label : String(format: "%.2f:1", Double(width) / Double(max(1, height)))
    }
}

enum FourCC {
    static func string(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "\(code)"
    }
}

@Observable
final class Camera: Identifiable {
    enum Kind: String {
        case usb, builtIn, continuity, deskView, virtual, external

        var symbol: String {
            switch self {
            case .usb: "web.camera"
            case .builtIn: "laptopcomputer"
            case .continuity: "iphone"
            case .deskView: "rectangle.and.hand.point.up.left"
            case .virtual: "camera.on.rectangle"
            case .external: "video"
            }
        }

        var label: String {
            switch self {
            case .usb: "USB webcam"
            case .builtIn: "Built-in camera"
            case .continuity: "Continuity Camera"
            case .deskView: "Desk View"
            case .virtual: "Virtual camera"
            case .external: "External camera"
            }
        }
    }

    let id: String
    let device: AVCaptureDevice
    let name: String
    let kind: Kind
    let formats: [CameraFormat]
    /// The format the system had selected before CamDeck touched the camera.
    let initialFormat: CameraFormat?
    private(set) var hardware: HardwareModel?
    /// Stable identity for saved settings: USB VID/PID/serial when known, else AVFoundation's unique ID.
    private(set) var key: String
    var isInUseByOtherApp: Bool
    var isSuspended: Bool

    @ObservationIgnored var onUsageChange: ((Camera) -> Void)?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    init(device: AVCaptureDevice) {
        self.device = device
        id = device.uniqueID
        name = device.localizedName
        key = device.uniqueID
        kind = Self.kind(of: device)
        let formats = device.formats.enumerated().map { CameraFormat(id: $0.offset, format: $0.element) }
        self.formats = formats
        initialFormat = formats.first { $0.format == device.activeFormat }
        isInUseByOtherApp = device.isInUseByAnotherApplication
        isSuspended = device.isSuspended

        observations = [
            device.observe(\.isInUseByAnotherApplication, options: [.new]) { [weak self] device, _ in
                let inUse = device.isInUseByAnotherApplication
                DispatchQueue.main.async {
                    guard let self, self.isInUseByOtherApp != inUse else { return }
                    self.isInUseByOtherApp = inUse
                    self.onUsageChange?(self)
                }
            },
            device.observe(\.isSuspended, options: [.new]) { [weak self] device, _ in
                let suspended = device.isSuspended
                DispatchQueue.main.async { self?.isSuspended = suspended }
            },
        ]
    }

    func attach(_ uvc: UVCDevice) {
        hardware = HardwareModel(device: uvc)
        key = CameraMatcher.stableKey(for: uvc)
    }

    var usb: UVCDevice? { hardware?.device }

    var subtitle: String {
        if let hardware {
            let count = hardware.isLoaded ? hardware.controls.count : hardware.device.supportedControls.count
            return "USB · \(count) hardware controls"
        }
        return kind == .usb ? "USB · software controls only" : kind.label
    }

    var activeFormat: CameraFormat? { formats.first { $0.format == device.activeFormat } }

    var activeFrameRate: Double {
        let duration = device.activeVideoMinFrameDuration
        guard duration.isValid, duration.seconds > 0 else { return activeFormat?.maxFrameRate ?? 30 }
        return (1 / duration.seconds * 100).rounded() / 100
    }

    var currentFormatSpec: FormatSpec? {
        activeFormat.map { FormatSpec(width: $0.width, height: $0.height, frameRate: activeFrameRate, pixelFormat: $0.pixelFormat) }
    }

    /// The closest format to a saved spec: same size (and pixel format if possible), nearest frame rate.
    func bestFormat(matching spec: FormatSpec) -> (format: CameraFormat, frameRate: Double)? {
        let sameSize = formats.filter { $0.width == spec.width && $0.height == spec.height }
        let candidates = sameSize.filter { $0.pixelFormat == spec.pixelFormat }.nilIfEmpty ?? sameSize
        let scored = candidates.compactMap { format -> (CameraFormat, Double, Double)? in
            guard let rate = format.frameRates.min(by: { abs($0 - spec.frameRate) < abs($1 - spec.frameRate) }) else { return nil }
            return (format, rate, abs(rate - spec.frameRate))
        }
        guard let best = scored.min(by: { $0.2 < $1.2 }) else { return nil }
        return (best.0, best.1)
    }

    /// Distinct resolutions, largest first.
    var resolutions: [CameraFormat] {
        var seen = Set<String>()
        return formats.sorted { ($0.width * $0.height, $0.maxFrameRate) > ($1.width * $1.height, $1.maxFrameRate) }
            .filter { seen.insert($0.resolutionKey).inserted }
    }

    static func order(_ a: Camera, _ b: Camera) -> Bool {
        let rank: [Kind: Int] = [.usb: 0, .external: 1, .continuity: 2, .builtIn: 3, .deskView: 4, .virtual: 5]
        return (rank[a.kind] ?? 9, a.name) < (rank[b.kind] ?? 9, b.name)
    }

    private static func kind(of device: AVCaptureDevice) -> Kind {
        switch device.deviceType {
        case .builtInWideAngleCamera: return .builtIn
        case .continuityCamera: return .continuity
        case .deskViewCamera: return .deskView
        default:
            switch device.transportType {
            case 0x7573_6220: return .usb      // 'usb '
            case 0x7669_7274: return .virtual  // 'virt'
            case 0x626C_746E: return .builtIn  // 'bltn'
            default: return device.modelID.hasPrefix("UVC") ? .usb : .external
            }
        }
    }
}

extension Array {
    var nilIfEmpty: [Element]? { isEmpty ? nil : self }
}

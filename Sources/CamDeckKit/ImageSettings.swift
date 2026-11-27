import CoreGraphics
import Foundation

public enum OutputAspect: String, Codable, CaseIterable, Sendable, Identifiable {
    case native
    case widescreen = "16:9"
    case standard = "4:3"
    case square = "1:1"
    case vertical = "9:16"
    case cinema = "21:9"

    public var id: String { rawValue }
    public var label: String { self == .native ? "Native" : rawValue }

    public var ratio: CGFloat? {
        switch self {
        case .native: nil
        case .widescreen: 16.0 / 9.0
        case .standard: 4.0 / 3.0
        case .square: 1
        case .vertical: 9.0 / 16.0
        case .cinema: 21.0 / 9.0
        }
    }
}

/// Size of CamDeck's processed output (preview, snapshots, recordings), by its short side.
/// Capturing above the output size is what makes digital zoom lossless.
public enum OutputResolution: Int, Codable, CaseIterable, Sendable, Identifiable {
    case capture = 0
    case p2160 = 2160
    case p1440 = 1440
    case p1080 = 1080
    case p720 = 720
    case p540 = 540

    public var id: Int { rawValue }
    public var label: String { self == .capture ? "Same as capture" : "\(rawValue)p" }
}

public enum Look: String, Codable, CaseIterable, Sendable, Identifiable {
    case none, mono, noir, tonal, chrome, fade, instant, process, transfer, sepia

    public var id: String { rawValue }
    public var label: String { self == .none ? "None" : rawValue.capitalized }

    public var filterName: String? {
        switch self {
        case .none: nil
        case .mono: "CIPhotoEffectMono"
        case .noir: "CIPhotoEffectNoir"
        case .tonal: "CIPhotoEffectTonal"
        case .chrome: "CIPhotoEffectChrome"
        case .fade: "CIPhotoEffectFade"
        case .instant: "CIPhotoEffectInstant"
        case .process: "CIPhotoEffectProcess"
        case .transfer: "CIPhotoEffectTransfer"
        case .sepia: "CISepiaTone"
        }
    }
}

/// CamDeck's software image pipeline settings. Everything here runs on the GPU
/// in CamDeck itself and applies to its preview, snapshots and recordings.
public struct ImageSettings: Codable, Hashable, Sendable {
    // Framing
    public var zoom: Double = 1               // 1...10
    public var panX: Double = 0               // -1...1, fraction of available travel
    public var panY: Double = 0               // -1...1, positive is up
    public var rotation: Int = 0              // 0, 90, 180, 270 (clockwise)
    public var mirror = false
    public var flip = false
    public var aspect: OutputAspect = .native
    public var outputResolution: OutputResolution = .capture

    // Light
    public var exposure: Double = 0           // EV, -2...2
    public var highlights: Double = 0         // 0...1 recovery
    public var shadows: Double = 0            // 0...1 lift
    public var contrast: Double = 1           // 0.5...1.5
    public var brightness: Double = 0         // -0.3...0.3
    public var gamma: Double = 1              // 0.5...2, above 1 brightens midtones
    public var hdr = false
    public var hdrStrength: Double = 0.6      // 0...1

    // Color
    public var temperature: Double = 0        // -100 (cool)...100 (warm)
    public var tint: Double = 0               // -100 (green)...100 (magenta)
    public var saturation: Double = 1         // 0...2
    public var vibrance: Double = 0           // -1...1
    public var hue: Double = 0                // degrees, -180...180

    // Detail & style
    public var sharpness: Double = 0          // 0...2
    public var noiseReduction: Double = 0     // 0...1
    public var vignette: Double = 0           // 0...1
    public var look: Look = .none

    public init() {}

    public static let neutral = ImageSettings()

    /// Settings with the framing kept and every tone, color and style adjustment reset.
    public var withNeutralAdjustments: ImageSettings {
        var reset = ImageSettings()
        reset.zoom = zoom
        reset.panX = panX
        reset.panY = panY
        reset.rotation = rotation
        reset.mirror = mirror
        reset.flip = flip
        reset.aspect = aspect
        reset.outputResolution = outputResolution
        return reset
    }

    public var withNeutralFraming: ImageSettings {
        var reset = self
        let neutral = ImageSettings()
        reset.zoom = neutral.zoom
        reset.panX = neutral.panX
        reset.panY = neutral.panY
        reset.rotation = neutral.rotation
        reset.mirror = neutral.mirror
        reset.flip = neutral.flip
        reset.aspect = neutral.aspect
        reset.outputResolution = neutral.outputResolution
        return reset
    }

    public var hasAdjustments: Bool { withNeutralAdjustments != self }

    // Decode field by field so libraries written by older versions keep loading.
    private enum CodingKeys: String, CodingKey {
        case zoom, panX, panY, rotation, mirror, flip, aspect, outputResolution
        case exposure, highlights, shadows, contrast, brightness, gamma, hdr, hdrStrength
        case temperature, tint, saturation, vibrance, hue
        case sharpness, noiseReduction, vignette, look
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        let d = ImageSettings()
        zoom = value(.zoom, d.zoom)
        panX = value(.panX, d.panX)
        panY = value(.panY, d.panY)
        rotation = value(.rotation, d.rotation)
        mirror = value(.mirror, d.mirror)
        flip = value(.flip, d.flip)
        aspect = value(.aspect, d.aspect)
        outputResolution = value(.outputResolution, d.outputResolution)
        exposure = value(.exposure, d.exposure)
        highlights = value(.highlights, d.highlights)
        shadows = value(.shadows, d.shadows)
        contrast = value(.contrast, d.contrast)
        brightness = value(.brightness, d.brightness)
        gamma = value(.gamma, d.gamma)
        hdr = value(.hdr, d.hdr)
        hdrStrength = value(.hdrStrength, d.hdrStrength)
        temperature = value(.temperature, d.temperature)
        tint = value(.tint, d.tint)
        saturation = value(.saturation, d.saturation)
        vibrance = value(.vibrance, d.vibrance)
        hue = value(.hue, d.hue)
        sharpness = value(.sharpness, d.sharpness)
        noiseReduction = value(.noiseReduction, d.noiseReduction)
        vignette = value(.vignette, d.vignette)
        look = value(.look, d.look)
    }
}

/// One-click starting points for the software adjustments (framing is left alone).
public struct ImagePreset: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let symbol: String
    public let configure: @Sendable (inout ImageSettings) -> Void

    public func applied(to settings: ImageSettings) -> ImageSettings {
        var result = settings.withNeutralAdjustments
        configure(&result)
        return result
    }

    public static let all: [ImagePreset] = [
        .init(id: "natural", name: "Natural", symbol: "leaf") { _ in },
        .init(id: "bright", name: "Bright & clear", symbol: "sun.max") {
            $0.exposure = 0.3; $0.shadows = 0.3; $0.vibrance = 0.2; $0.sharpness = 0.3
        },
        .init(id: "hdr", name: "Smart HDR", symbol: "camera.filters") {
            $0.hdr = true; $0.hdrStrength = 0.7
        },
        .init(id: "warm", name: "Warm & soft", symbol: "flame") {
            $0.temperature = 25; $0.contrast = 0.95; $0.noiseReduction = 0.3; $0.vibrance = 0.1
        },
        .init(id: "cool", name: "Cool & crisp", symbol: "snowflake") {
            $0.temperature = -15; $0.contrast = 1.08; $0.sharpness = 0.5
        },
        .init(id: "lowlight", name: "Low light boost", symbol: "moon.stars") {
            $0.exposure = 0.6; $0.shadows = 0.4; $0.noiseReduction = 0.6; $0.highlights = 0.2
        },
        .init(id: "studio", name: "Studio", symbol: "person.crop.square") {
            $0.contrast = 1.1; $0.vibrance = 0.15; $0.vignette = 0.25; $0.sharpness = 0.3; $0.hdr = true; $0.hdrStrength = 0.3
        },
        .init(id: "mono", name: "Black & white", symbol: "circle.lefthalf.filled") {
            $0.look = .mono; $0.contrast = 1.1
        },
    ]
}

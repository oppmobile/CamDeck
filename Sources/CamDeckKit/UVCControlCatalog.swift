import Foundation

public enum UVCUnitKind: String, Codable, Sendable {
    case cameraTerminal
    case processingUnit
}

public enum UVCControlGroup: String, CaseIterable, Sendable {
    case framing = "Zoom & Framing"
    case exposure = "Exposure"
    case focus = "Focus"
    case whiteBalance = "White Balance"
    case image = "Image"
    case advanced = "Advanced"

    public var symbol: String {
        switch self {
        case .framing: "plus.magnifyingglass"
        case .exposure: "sun.max"
        case .focus: "scope"
        case .whiteBalance: "thermometer.medium"
        case .image: "slider.horizontal.3"
        case .advanced: "gearshape.2"
        }
    }
}

public struct UVCMenuOption: Hashable, Sendable {
    public let value: Int
    public let label: String
}

public enum UVCControlKind: Hashable, Sendable {
    case range
    case toggle
    case menu([UVCMenuOption])
    case autoExposureMode
    case pair(String, String)
}

/// UVC 1.5 auto-exposure modes (a bitmask in GET_RES, a single bit in GET/SET_CUR).
public enum AutoExposureMode: Int, CaseIterable, Sendable {
    case manual = 1
    case auto = 2
    case shutterPriority = 4
    case aperturePriority = 8

    public var label: String {
        switch self {
        case .manual: "Manual"
        case .auto: "Auto"
        case .shutterPriority: "Shutter priority"
        case .aperturePriority: "Auto (aperture priority)"
        }
    }
}

public struct UVCControlSpec: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let unit: UVCUnitKind
    public let selector: UInt8
    public let bit: Int
    public let length: Int
    public let signed: Bool
    public let kind: UVCControlKind
    public let group: UVCControlGroup
    public let symbol: String
    public let help: String
    /// The automatic control that, while on, takes this control over.
    public let governedBy: String?

    public var components: Int {
        if case .pair = kind { return 2 }
        return 1
    }

    public var isAutomation: Bool { UVCControlCatalog.automationIDs.contains(id) }

    /// Read-only or momentary controls are left out of profiles.
    public var isPersistable: Bool { id != "privacy" }

    public func decode(_ bytes: [UInt8]) -> [Int] {
        let size = length / components
        return (0..<components).map { index in
            var raw: UInt64 = 0
            for byte in 0..<size where index * size + byte < bytes.count {
                raw |= UInt64(bytes[index * size + byte]) << (8 * UInt64(byte))
            }
            if signed, size < 8 {
                let signBit = UInt64(1) << UInt64(size * 8 - 1)
                if raw & signBit != 0 { raw |= ~((signBit << 1) &- 1) }
                return Int(Int64(bitPattern: raw))
            }
            return Int(raw)
        }
    }

    public func encode(_ values: [Int]) -> [UInt8] {
        let size = length / components
        var bytes = [UInt8](repeating: 0, count: length)
        for index in 0..<components {
            let raw = UInt64(bitPattern: Int64(index < values.count ? values[index] : 0))
            for byte in 0..<size {
                bytes[index * size + byte] = UInt8(truncatingIfNeeded: raw >> (8 * UInt64(byte)))
            }
        }
        return bytes
    }
}

/// What a camera reports for one control.
public struct UVCControlReading: Sendable, Equatable {
    public var info: UInt8
    public var minimum: [Int]?
    public var maximum: [Int]?
    public var resolution: [Int]?
    public var defaultValue: [Int]?
    public var current: [Int]

    public init(info: UInt8, minimum: [Int]?, maximum: [Int]?, resolution: [Int]?, defaultValue: [Int]?, current: [Int]) {
        self.info = info
        self.minimum = minimum
        self.maximum = maximum
        self.resolution = resolution
        self.defaultValue = defaultValue
        self.current = current
    }

    public var supportsGet: Bool { info & 0x01 != 0 }
    public var supportsSet: Bool { info & 0x02 != 0 }
    public var disabledByAutomaticMode: Bool { info & 0x04 != 0 }
    public var autoUpdates: Bool { info & 0x08 != 0 }
    public var isAsynchronous: Bool { info & 0x10 != 0 }

    /// Range of one component, when the camera reported a sane minimum and maximum.
    public func range(_ component: Int = 0) -> ClosedRange<Int>? {
        guard let lo = minimum?[safe: component], let hi = maximum?[safe: component], hi > lo else { return nil }
        return lo...hi
    }

    public func step(_ component: Int = 0) -> Int { max(1, resolution?[safe: component] ?? 1) }

    /// Clamps to the reported range and snaps to the reported resolution.
    public func normalized(_ value: [Int]) -> [Int] {
        value.enumerated().map { index, raw in
            guard let range = range(index) else { return raw }
            let step = self.step(index)
            let clamped = min(max(raw, range.lowerBound), range.upperBound)
            let snapped = range.lowerBound + Int((Double(clamped - range.lowerBound) / Double(step)).rounded()) * step
            return min(snapped, range.upperBound)
        }
    }

    /// Auto-exposure modes the camera accepts. GET_RES should be the bitmap, but many
    /// cameras misreport it, so the current and default modes are folded in too.
    public var supportedExposureModes: [AutoExposureMode] {
        var bitmap = 1 | (resolution?.first ?? 0) | (current.first ?? 0) | (defaultValue?.first ?? 0)
        if let maximum = maximum?.first, maximum > 0, maximum & (maximum - 1) == 0 { bitmap |= maximum }
        return AutoExposureMode.allCases.filter { bitmap & $0.rawValue != 0 }
    }
}

public enum UVCControlCatalog {
    public static let automationIDs: Set<String> = [
        "autoExposureMode", "focusAuto", "whiteBalanceTemperatureAuto", "whiteBalanceComponentAuto", "hueAuto", "contrastAuto",
    ]

    public static func spec(id: String) -> UVCControlSpec? { byID[id] }

    /// Whether `governor` (set to `value`) keeps `target` under automatic control.
    public static func isAutomatic(_ governor: UVCControlSpec, value: [Int], governing target: UVCControlSpec) -> Bool {
        let raw = value.first ?? 0
        if governor.id == "autoExposureMode" {
            switch target.id {
            case "exposureTime": return raw & (AutoExposureMode.auto.rawValue | AutoExposureMode.aperturePriority.rawValue) != 0
            case "iris": return raw & (AutoExposureMode.auto.rawValue | AutoExposureMode.shutterPriority.rawValue) != 0
            default: return raw != AutoExposureMode.manual.rawValue
            }
        }
        return raw != 0
    }

    /// Controls whose enabled state depends on `spec`.
    public static func dependents(of spec: UVCControlSpec) -> [UVCControlSpec] {
        all.filter { $0.governedBy == spec.id }
    }

    private static let byID: [String: UVCControlSpec] = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    // Selector values and bmControls bit positions follow the UVC 1.5 specification
    // (camera terminal: table 3-6, processing unit: table 3-8, selectors: appendix A.9).
    public static let all: [UVCControlSpec] = [
        // Zoom & framing
        .init(id: "zoom", name: "Optical zoom", unit: .cameraTerminal, selector: 0x0B, bit: 9, length: 2, signed: false,
              kind: .range, group: .framing, symbol: "plus.magnifyingglass",
              help: "The camera's own zoom. It applies to every app that uses the camera.", governedBy: nil),
        .init(id: "digitalMultiplier", name: "Camera digital zoom", unit: .processingUnit, selector: 0x0E, bit: 14, length: 2, signed: false,
              kind: .range, group: .framing, symbol: "plus.viewfinder",
              help: "Digital zoom performed inside the camera. Applies to every app.", governedBy: nil),
        .init(id: "digitalMultiplierLimit", name: "Digital zoom limit", unit: .processingUnit, selector: 0x0F, bit: 15, length: 2, signed: false,
              kind: .range, group: .framing, symbol: "arrow.up.left.and.arrow.down.right",
              help: "Upper bound for the camera's digital zoom.", governedBy: nil),
        .init(id: "panTilt", name: "Pan & tilt", unit: .cameraTerminal, selector: 0x0D, bit: 11, length: 8, signed: true,
              kind: .pair("Pan", "Tilt"), group: .framing, symbol: "arrow.up.and.down.and.arrow.left.and.right",
              help: "Moves the view horizontally and vertically (arc-seconds).", governedBy: nil),
        .init(id: "roll", name: "Roll", unit: .cameraTerminal, selector: 0x0F, bit: 13, length: 2, signed: true,
              kind: .range, group: .framing, symbol: "rotate.right",
              help: "Rotates the image (degrees).", governedBy: nil),

        // Exposure
        .init(id: "autoExposureMode", name: "Exposure mode", unit: .cameraTerminal, selector: 0x02, bit: 1, length: 1, signed: false,
              kind: .autoExposureMode, group: .exposure, symbol: "camera.aperture",
              help: "Automatic exposure lets the camera pick exposure time; manual uses the slider below.", governedBy: nil),
        .init(id: "exposureTime", name: "Exposure time", unit: .cameraTerminal, selector: 0x04, bit: 3, length: 4, signed: false,
              kind: .range, group: .exposure, symbol: "timer",
              help: "Shutter time in units of 100 µs. Longer is brighter but can blur motion or lower the frame rate.", governedBy: "autoExposureMode"),
        .init(id: "autoExposurePriority", name: "Let frame rate drop in low light", unit: .cameraTerminal, selector: 0x03, bit: 2, length: 1, signed: false,
              kind: .toggle, group: .exposure, symbol: "speedometer",
              help: "Allows longer exposures (and a lower frame rate) when automatic exposure needs more light.", governedBy: nil),
        .init(id: "gain", name: "Gain", unit: .processingUnit, selector: 0x04, bit: 9, length: 2, signed: false,
              kind: .range, group: .exposure, symbol: "dial.medium",
              help: "Sensor amplification. Brightens the image at the cost of noise.", governedBy: nil),
        .init(id: "backlightCompensation", name: "Backlight compensation (WDR)", unit: .processingUnit, selector: 0x01, bit: 8, length: 2, signed: false,
              kind: .range, group: .exposure, symbol: "sun.haze",
              help: "Balances bright backgrounds against faces. Many cameras label this HDR or WDR.", governedBy: nil),
        .init(id: "iris", name: "Iris", unit: .cameraTerminal, selector: 0x09, bit: 7, length: 2, signed: false,
              kind: .range, group: .exposure, symbol: "camera.aperture",
              help: "Aperture in f-stop × 100.", governedBy: "autoExposureMode"),

        // Focus
        .init(id: "focusAuto", name: "Autofocus", unit: .cameraTerminal, selector: 0x08, bit: 17, length: 1, signed: false,
              kind: .toggle, group: .focus, symbol: "viewfinder",
              help: "Continuous autofocus.", governedBy: nil),
        .init(id: "focus", name: "Focus distance", unit: .cameraTerminal, selector: 0x06, bit: 5, length: 2, signed: false,
              kind: .range, group: .focus, symbol: "scope",
              help: "Manual focus position. Turn on focus peaking in the preview to see what is sharp.", governedBy: "focusAuto"),
        .init(id: "focusSimple", name: "Focus range", unit: .cameraTerminal, selector: 0x12, bit: 19, length: 1, signed: false,
              kind: .menu([.init(value: 0, label: "Full range"), .init(value: 1, label: "Macro"), .init(value: 2, label: "People"), .init(value: 3, label: "Scene")]),
              group: .focus, symbol: "camera.macro",
              help: "Hints the autofocus at a distance range.", governedBy: nil),

        // White balance
        .init(id: "whiteBalanceTemperatureAuto", name: "Auto white balance", unit: .processingUnit, selector: 0x0B, bit: 12, length: 1, signed: false,
              kind: .toggle, group: .whiteBalance, symbol: "thermometer.medium",
              help: "Lets the camera choose the color temperature.", governedBy: nil),
        .init(id: "whiteBalanceTemperature", name: "Temperature", unit: .processingUnit, selector: 0x0A, bit: 6, length: 2, signed: false,
              kind: .range, group: .whiteBalance, symbol: "thermometer.sun",
              help: "Lower values look warmer, higher values cooler.", governedBy: "whiteBalanceTemperatureAuto"),
        .init(id: "whiteBalanceComponentAuto", name: "Auto white balance (components)", unit: .processingUnit, selector: 0x0D, bit: 13, length: 1, signed: false,
              kind: .toggle, group: .whiteBalance, symbol: "circle.lefthalf.filled",
              help: "Lets the camera choose the blue and red balance.", governedBy: nil),
        .init(id: "whiteBalanceComponent", name: "White balance components", unit: .processingUnit, selector: 0x0C, bit: 7, length: 4, signed: false,
              kind: .pair("Blue", "Red"), group: .whiteBalance, symbol: "circle.lefthalf.filled",
              help: "Blue and red channel balance.", governedBy: "whiteBalanceComponentAuto"),

        // Image
        .init(id: "brightness", name: "Brightness", unit: .processingUnit, selector: 0x02, bit: 0, length: 2, signed: true,
              kind: .range, group: .image, symbol: "sun.min", help: "Overall image brightness.", governedBy: nil),
        .init(id: "contrastAuto", name: "Auto contrast", unit: .processingUnit, selector: 0x13, bit: 18, length: 1, signed: false,
              kind: .toggle, group: .image, symbol: "circle.righthalf.filled", help: "Lets the camera adjust contrast.", governedBy: nil),
        .init(id: "contrast", name: "Contrast", unit: .processingUnit, selector: 0x03, bit: 1, length: 2, signed: false,
              kind: .range, group: .image, symbol: "circle.righthalf.filled", help: "Difference between light and dark areas.", governedBy: "contrastAuto"),
        .init(id: "saturation", name: "Saturation", unit: .processingUnit, selector: 0x07, bit: 3, length: 2, signed: false,
              kind: .range, group: .image, symbol: "drop.halffull", help: "Color intensity.", governedBy: nil),
        .init(id: "hueAuto", name: "Auto hue", unit: .processingUnit, selector: 0x10, bit: 11, length: 1, signed: false,
              kind: .toggle, group: .image, symbol: "paintpalette", help: "Lets the camera adjust hue.", governedBy: nil),
        .init(id: "hue", name: "Hue", unit: .processingUnit, selector: 0x06, bit: 2, length: 2, signed: true,
              kind: .range, group: .image, symbol: "paintpalette", help: "Shifts all colors around the color wheel.", governedBy: "hueAuto"),
        .init(id: "sharpness", name: "Sharpness", unit: .processingUnit, selector: 0x08, bit: 4, length: 2, signed: false,
              kind: .range, group: .image, symbol: "triangle", help: "Edge enhancement inside the camera.", governedBy: nil),
        .init(id: "gamma", name: "Gamma", unit: .processingUnit, selector: 0x09, bit: 5, length: 2, signed: false,
              kind: .range, group: .image, symbol: "chart.line.uptrend.xyaxis", help: "Midtone brightness curve.", governedBy: nil),

        // Advanced
        .init(id: "powerLineFrequency", name: "Anti-flicker", unit: .processingUnit, selector: 0x05, bit: 10, length: 1, signed: false,
              kind: .menu([.init(value: 0, label: "Off"), .init(value: 1, label: "50 Hz"), .init(value: 2, label: "60 Hz"), .init(value: 3, label: "Auto")]),
              group: .advanced, symbol: "lightbulb.led",
              help: "Match your mains frequency to remove banding from artificial lights (50 Hz in Europe/Asia, 60 Hz in the Americas).", governedBy: nil),
        .init(id: "privacy", name: "Privacy shutter", unit: .cameraTerminal, selector: 0x11, bit: 18, length: 1, signed: false,
              kind: .toggle, group: .advanced, symbol: "eye.slash", help: "Blanks the camera's image at the hardware level.", governedBy: nil),
        .init(id: "scanningMode", name: "Progressive scan", unit: .cameraTerminal, selector: 0x01, bit: 0, length: 1, signed: false,
              kind: .toggle, group: .advanced, symbol: "rectangle.split.3x1", help: "Progressive (on) or interlaced (off) scanning.", governedBy: nil),
    ]
}

extension Array {
    public subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - Display formatting

public enum UVCFormat {
    /// Human-readable text for a control value.
    public static func describe(_ spec: UVCControlSpec, _ value: [Int], reading: UVCControlReading?) -> String {
        let raw = value.first ?? 0
        switch spec.id {
        case "exposureTime":
            return shutter(units100us: raw)
        case "whiteBalanceTemperature":
            // Some cameras use small preset indexes instead of kelvin.
            if let maximum = reading?.maximum?.first, maximum < 1000 { return "Preset \(raw)" }
            return "\(raw) K"
        case "zoom", "digitalMultiplier":
            if let minimum = reading?.minimum?.first, minimum > 0 {
                return String(format: "%.1f×", Double(raw) / Double(minimum))
            }
            return percent(raw, reading)
        case "panTilt":
            return value.map { String(format: "%.1f°", Double($0) / 3600) }.joined(separator: " / ")
        case "roll":
            return "\(raw)°"
        case "iris":
            return String(format: "f/%.1f", Double(raw) / 100)
        default:
            if spec.components == 2 { return value.map(String.init).joined(separator: " / ") }
            return "\(raw)"
        }
    }

    public static func shutter(units100us: Int) -> String {
        let seconds = Double(units100us) / 10_000
        guard seconds > 0 else { return "—" }
        if seconds >= 0.5 { return String(format: "%.1f s", seconds) }
        return "1/\(Int((1 / seconds).rounded())) s"
    }

    public static func percent(_ raw: Int, _ reading: UVCControlReading?) -> String {
        guard let range = reading?.range() else { return "\(raw)" }
        let fraction = Double(raw - range.lowerBound) / Double(range.upperBound - range.lowerBound)
        return "\(Int((fraction * 100).rounded()))%"
    }
}

import AVFoundation
import CamDeckKit
import CoreImage
import Foundation

// camdeckctl — control any UVC webcam from the terminal, scripts or Shortcuts.

let usage = """
camdeckctl — vendor-agnostic webcam control

USAGE
  camdeckctl list                            Cameras and whether they expose hardware controls
  camdeckctl controls [-c CAMERA]            Every supported control with range, default and value
  camdeckctl get CONTROL [-c CAMERA]         Print one control's value
  camdeckctl set CONTROL VALUE [VALUE2] [-c CAMERA]
                                             Set a control (on/off, auto/manual, numbers, or 50%)
  camdeckctl zoom in|out|reset|VALUE [-c CAMERA]
  camdeckctl reset [-c CAMERA]               Restore factory defaults
  camdeckctl dump [-c CAMERA]                Current values as JSON
  camdeckctl apply FILE.json [-c CAMERA]     Apply values from a JSON dump
  camdeckctl profiles                        Profiles saved in the CamDeck app
  camdeckctl profile NAME [-c CAMERA]        Apply a saved profile's camera settings
  camdeckctl formats [-c CAMERA]             Capture resolutions and frame rates
  camdeckctl xu [-c CAMERA]                  Inspect vendor extension units (read-only)
  camdeckctl selftest                        Check the image pipeline and value coding

CAMERA is an index from `list`, part of the camera's name, or a USB ID like 046d:085e.
CONTROL names: \(UVCControlCatalog.all.map(\.id).joined(separator: ", "))
"""

struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func videoDevices() -> [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
                                     mediaType: .video, position: .unspecified).devices
}

func uvcCamera(_ selector: String?) throws -> UVCDevice {
    let devices = UVCDevice.all()
    guard !devices.isEmpty else { throw CLIError("No camera with hardware (UVC) controls is connected.") }
    guard let selector else { return devices[0] }
    if let index = Int(selector) {
        // Index into `list`, which shows AVFoundation cameras.
        let avDevices = videoDevices()
        guard avDevices.indices.contains(index) else { throw CLIError("No camera at index \(index).") }
        let device = avDevices[index]
        guard let match = CameraMatcher.match(uniqueID: device.uniqueID, modelID: device.modelID, name: device.localizedName, among: devices) else {
            throw CLIError("\(device.localizedName) has no hardware (UVC) controls.")
        }
        return match
    }
    if let match = devices.first(where: { $0.usbID.caseInsensitiveCompare(selector) == .orderedSame }) { return match }
    if let match = devices.first(where: { $0.productName.localizedCaseInsensitiveContains(selector) }) { return match }
    for device in videoDevices() where device.localizedName.localizedCaseInsensitiveContains(selector) {
        if let match = CameraMatcher.match(uniqueID: device.uniqueID, modelID: device.modelID, name: device.localizedName, among: devices) {
            return match
        }
    }
    throw CLIError("No UVC camera matches “\(selector)”. Try `camdeckctl list`.")
}

func avCamera(_ selector: String?) throws -> AVCaptureDevice {
    let devices = videoDevices()
    guard !devices.isEmpty else { throw CLIError("No cameras found.") }
    guard let selector else {
        return devices.first(where: { $0.deviceType == .external }) ?? devices[0]
    }
    if let index = Int(selector), devices.indices.contains(index) { return devices[index] }
    if let match = devices.first(where: { $0.localizedName.localizedCaseInsensitiveContains(selector) }) { return match }
    let uvc = try uvcCamera(selector)
    if let match = devices.first(where: { USBIdentity(uniqueID: $0.uniqueID, modelID: $0.modelID).map { $0.vendorID == uvc.vendorID && $0.productID == uvc.productID } ?? false }) {
        return match
    }
    throw CLIError("No camera matches “\(selector)”.")
}

func control(_ name: String) throws -> UVCControlSpec {
    if let spec = UVCControlCatalog.spec(id: name) { return spec }
    if let spec = UVCControlCatalog.all.first(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame || $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
        return spec
    }
    throw CLIError("Unknown control “\(name)”. Known controls: \(UVCControlCatalog.all.map(\.id).joined(separator: ", "))")
}

func parseValue(_ words: [String], for spec: UVCControlSpec, reading: UVCControlReading) throws -> [Int] {
    guard !words.isEmpty else { throw CLIError("Missing value for \(spec.id).") }
    func one(_ word: String, component: Int) throws -> Int {
        let lower = word.lowercased()
        switch lower {
        case "on", "true", "yes": return 1
        case "off", "false", "no": return 0
        case "default": return reading.defaultValue?[safe: component] ?? 0
        case "min": return reading.minimum?[safe: component] ?? 0
        case "max": return reading.maximum?[safe: component] ?? 0
        default: break
        }
        if spec.kind == .autoExposureMode {
            switch lower {
            case "manual": return AutoExposureMode.manual.rawValue
            case "auto": return reading.supportedExposureModes.contains(.aperturePriority) ? AutoExposureMode.aperturePriority.rawValue : AutoExposureMode.auto.rawValue
            case "shutter": return AutoExposureMode.shutterPriority.rawValue
            case "aperture": return AutoExposureMode.aperturePriority.rawValue
            default: break
            }
        }
        if case .menu(let options) = spec.kind, let option = options.first(where: { $0.label.lowercased().replacingOccurrences(of: " ", with: "") == lower.replacingOccurrences(of: " ", with: "") }) {
            return option.value
        }
        if lower.hasSuffix("%"), let percent = Double(lower.dropLast()), let range = reading.range(component) {
            return range.lowerBound + Int((Double(range.upperBound - range.lowerBound) * percent / 100).rounded())
        }
        guard let number = Int(word) else { throw CLIError("“\(word)” is not a valid value for \(spec.id).") }
        return number
    }
    var values = try words.prefix(spec.components).enumerated().map { try one($0.element, component: $0.offset) }
    if values.count < spec.components { values += reading.current.dropFirst(values.count) }
    return reading.normalized(values)
}

func describe(_ spec: UVCControlSpec, _ reading: UVCControlReading) -> String {
    UVCFormat.describe(spec, reading.current, reading: reading)
}

func printTable(_ rows: [[String]]) {
    guard let first = rows.first else { return }
    let widths = (0..<first.count).map { column in rows.map { $0[safe: column]?.count ?? 0 }.max() ?? 0 }
    for row in rows {
        print(row.enumerated().map { $0.element.padding(toLength: widths[$0.offset], withPad: " ", startingAt: 0) }.joined(separator: "  "))
    }
}

func options(_ arguments: [String]) -> (positional: [String], camera: String?) {
    var positional: [String] = []
    var camera: String?
    var iterator = arguments.makeIterator()
    while let argument = iterator.next() {
        if argument == "-c" || argument == "--camera" { camera = iterator.next() } else { positional.append(argument) }
    }
    return (positional, camera)
}

// MARK: - Commands

func list() {
    let uvc = UVCDevice.all()
    let devices = videoDevices()
    if devices.isEmpty { print("No cameras found.") }
    for (index, device) in devices.enumerated() {
        let match = CameraMatcher.match(uniqueID: device.uniqueID, modelID: device.modelID, name: device.localizedName, among: uvc)
        let kind: String = switch device.deviceType {
        case .builtInWideAngleCamera: "built-in"
        case .continuityCamera: "Continuity Camera"
        case .deskViewCamera: "Desk View"
        default: device.transportType == 0x7573_6220 ? "USB" : "external"
        }
        print("[\(index)] \(device.localizedName) — \(kind)\(device.isInUseByAnotherApplication ? ", in use by another app" : "")")
        if let match {
            print("    USB \(match.usbID) · \(match.vendorName.isEmpty ? "unknown vendor" : match.vendorName) · UVC \(match.uvcVersionString) · \(match.supportedControls.count) hardware controls")
        } else {
            print("    no UVC hardware controls (software adjustments only)")
        }
    }
    let unmatched = uvc.filter { device in !devices.contains { CameraMatcher.match(uniqueID: $0.uniqueID, modelID: $0.modelID, name: $0.localizedName, among: [device]) != nil } }
    for device in unmatched {
        print("[–] \(device.productName) — UVC \(device.usbID), not visible to AVFoundation")
    }
}

func controls(_ device: UVCDevice) {
    print("\(device.productName) (\(device.usbID)) — UVC \(device.uvcVersionString)")
    var rows = [["CONTROL", "VALUE", "RAW", "MIN", "MAX", "STEP", "DEFAULT", "NOTES"]]
    for spec in device.supportedControls {
        do {
            let reading = try device.read(spec)
            var notes: [String] = []
            if !reading.supportsSet { notes.append("read-only") }
            if reading.disabledByAutomaticMode { notes.append("auto") }
            if spec.kind == .autoExposureMode { notes.append("modes: " + reading.supportedExposureModes.map(\.label).joined(separator: ", ")) }
            let fmt = { (v: [Int]?) in v.map { $0.map(String.init).joined(separator: "/") } ?? "–" }
            rows.append([spec.id, describe(spec, reading), fmt(reading.current), fmt(reading.minimum), fmt(reading.maximum),
                         fmt(reading.resolution), fmt(reading.defaultValue), notes.joined(separator: "; ")])
        } catch {
            rows.append([spec.id, "error", "", "", "", "", "", "\(error)"])
        }
    }
    printTable(rows)
    let missing = UVCControlCatalog.all.filter { !device.supports($0) }.map(\.id)
    if !missing.isEmpty { print("\nNot supported by this camera: \(missing.joined(separator: ", "))") }
}

func zoom(_ device: UVCDevice, _ argument: String) throws {
    let spec = [UVCControlCatalog.spec(id: "zoom")!, UVCControlCatalog.spec(id: "digitalMultiplier")!].first(where: device.supports)
    guard let spec else {
        throw CLIError("\(device.productName) has no hardware zoom. Use the CamDeck app's digital zoom instead.")
    }
    let reading = try device.read(spec)
    guard let range = reading.range() else { throw CLIError("The camera didn't report a zoom range.") }
    let step = max(reading.step(), (range.upperBound - range.lowerBound) / 20)
    let target: [Int]
    switch argument {
    case "in": target = [reading.current[0] + step]
    case "out": target = [reading.current[0] - step]
    case "reset": target = reading.defaultValue ?? [range.lowerBound]
    default: target = try parseValue([argument], for: spec, reading: reading)
    }
    try device.write(spec, reading.normalized(target))
    print("\(spec.name): \(UVCFormat.describe(spec, try device.readCurrent(spec), reading: reading))")
}

func formats(_ device: AVCaptureDevice) {
    print(device.localizedName)
    var rows = [["RESOLUTION", "ASPECT", "PIXEL FORMAT", "FRAME RATES", ""]]
    for format in device.formats {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let ratio = aspectLabel(Int(dimensions.width), Int(dimensions.height))
        let rates = format.videoSupportedFrameRateRanges.map { $0.minFrameRate == $0.maxFrameRate ? String(format: "%.0f", $0.maxFrameRate) : String(format: "%.0f–%.0f", $0.minFrameRate, $0.maxFrameRate) }
        rows.append(["\(dimensions.width)×\(dimensions.height)", ratio, fourCC(CMFormatDescriptionGetMediaSubType(format.formatDescription)),
                     rates.joined(separator: ", ") + " fps", device.activeFormat == format ? "active" : ""])
    }
    printTable(rows)
}

func aspectLabel(_ width: Int, _ height: Int) -> String {
    func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
    let divisor = max(1, gcd(width, height))
    let label = "\(width / divisor):\(height / divisor)"
    return ["16:9", "4:3", "1:1", "9:16", "3:4", "16:10", "21:9", "5:4", "3:2"].contains(label) ? label : String(format: "%.2f:1", Double(width) / Double(height))
}

func fourCC(_ code: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
    return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "\(code)"
}

func inspectExtensionUnits(_ device: UVCDevice) {
    guard !device.extensionUnits.isEmpty else { print("\(device.productName) has no extension units."); return }
    print("Extension units are vendor-specific and undocumented, so camdeckctl only reads them.")
    for unit in device.extensionUnits {
        print("\nUnit \(unit.unitID)  GUID \(unit.guid)  \(unit.controlCount) controls")
        for control in device.inspect(unit) {
            let length = control.length.map(String.init) ?? "?"
            let info = control.info.map { String(format: "0x%02x", $0) } ?? "?"
            let current = control.current.map { $0.map { String(format: "%02x", $0) }.joined(separator: " ") } ?? "–"
            print("  selector \(control.selector): length \(length), info \(info), current \(current)")
        }
    }
}

// MARK: - Self test

func selftest() throws {
    var failures = 0
    func check(_ condition: Bool, _ label: String) {
        print("\(condition ? "PASS" : "FAIL")  \(label)")
        if !condition { failures += 1 }
    }

    // Value coding round trips, including sign extension and two-component controls.
    let brightness = UVCControlCatalog.spec(id: "brightness")!
    check(brightness.decode(brightness.encode([-5])) == [-5], "signed 16-bit round trip")
    let panTilt = UVCControlCatalog.spec(id: "panTilt")!
    check(panTilt.decode(panTilt.encode([-36000, 72000])) == [-36000, 72000], "pan/tilt pair round trip")
    let exposure = UVCControlCatalog.spec(id: "exposureTime")!
    check(exposure.decode([0x4E, 0, 0, 0]) == [78], "unsigned 32-bit decode")
    check(UVCFormat.shutter(units100us: 78) == "1/128 s", "shutter formatting (\(UVCFormat.shutter(units100us: 78)))")
    let reading = UVCControlReading(info: 3, minimum: [0], maximum: [20], resolution: [2], defaultValue: [10], current: [10])
    check(reading.normalized([7]) == [8] && reading.normalized([99]) == [20], "clamp and snap to resolution")
    let aeReading = UVCControlReading(info: 3, minimum: [1], maximum: [8], resolution: [1], defaultValue: [2], current: [8])
    check(aeReading.supportedExposureModes == [.manual, .auto, .aperturePriority], "exposure modes despite a misreported GET_RES")

    // Identity parsing for AVFoundation's UVC identifiers.
    let identity = USBIdentity(uniqueID: "0x11000002462f828", modelID: "UVC Camera VendorID_9314 ProductID_63528")
    check(identity == USBIdentity(locationID: 0x0110_0000, vendorID: 0x2462, productID: 0xF828), "unique ID parsing")

    // Framing geometry: a 4K capture with 1080p output is lossless up to 2x.
    var settings = ImageSettings()
    settings.outputResolution = .p1080
    settings.zoom = 2
    let geometry = FrameProcessor.geometry(source: CGSize(width: 3840, height: 2160), settings: settings)
    check(geometry.outputSize == CGSize(width: 1920, height: 1080) && geometry.isLossless && abs(geometry.losslessZoomLimit - 2) < 0.001,
          "4K → 1080p lossless limit 2× (scale \(geometry.scale))")
    settings.aspect = .vertical
    settings.zoom = 1
    let vertical = FrameProcessor.geometry(source: CGSize(width: 1920, height: 1080), settings: settings)
    check(vertical.outputSize == CGSize(width: 1080, height: 1920), "9:16 output is 1080×1920 (\(vertical.outputSize))")

    // Rendering: run the full pipeline on a synthetic frame.
    let context = CIContext(options: [.cacheIntermediates: false])
    let analyzer = FrameAnalyzer(context: context)
    let source = CIFilter(name: "CICheckerboardGenerator", parameters: [
        "inputWidth": 40,
        "inputColor0": CIColor(red: 0.8, green: 0.8, blue: 0.8),
        "inputColor1": CIColor(red: 0.2, green: 0.2, blue: 0.2),
    ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 1280, height: 720))
    let processor = FrameProcessor()
    var everything = ImageSettings()
    everything.zoom = 1.6; everything.panX = 0.5; everything.rotation = 90; everything.mirror = true
    everything.exposure = 0.3; everything.hdr = true; everything.highlights = 0.2; everything.shadows = 0.3
    everything.temperature = 30; everything.tint = -10; everything.saturation = 1.2; everything.vibrance = 0.2; everything.hue = 10
    everything.gamma = 1.1; everything.sharpness = 0.5; everything.noiseReduction = 0.4; everything.vignette = 0.3; everything.look = .chrome
    processor.settings = everything
    let (output, outputGeometry) = processor.process(source)
    check(output.extent == CGRect(origin: .zero, size: outputGeometry.outputSize) && outputGeometry.outputSize == CGSize(width: 720, height: 1280),
          "rotated pipeline output is 720×1280 (\(output.extent.size))")
    check(context.createCGImage(output, from: output.extent) != nil, "full pipeline renders")
    var overlays = OverlayOptions()
    overlays.zebra = true; overlays.focusPeaking = true
    check(context.createCGImage(FrameProcessor.overlay(output, options: overlays), from: output.extent) != nil, "zebra and focus peaking render")
    check((analyzer.histogram(of: output)?.luma.count ?? 0) == 64, "histogram has 64 bins")

    // Rotation direction: the top-left corner should move to the top-right for 90° clockwise.
    let marker = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 70, width: 10, height: 10))
        .composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: 160, height: 80)))
    var rotate = ImageSettings(); rotate.rotation = 90
    let rotated = FrameProcessor.orient(marker, rotate)
    let topRight = analyzer.averageColor(of: rotated.cropped(to: CGRect(x: rotated.extent.maxX - 10, y: rotated.extent.maxY - 10, width: 10, height: 10)))
    check((topRight?.x ?? 0) > 0.5, "90° rotation is clockwise")

    // White balance direction and auto-enhance convergence.
    var warm = ImageSettings(); warm.temperature = 60
    let warmed = FrameProcessor.adjust(source, warm, FrameProcessor.geometry(source: source.extent.size, settings: warm))
    let warmAverage = analyzer.averageColor(of: warmed)!
    check(warmAverage.x > warmAverage.z, "positive temperature warms the image")
    var auto = warm
    auto.autoEnhance(average: warmAverage, histogram: nil)
    check(auto.temperature < warm.temperature, "auto enhance cools a warm frame (\(Int(warm.temperature)) → \(Int(auto.temperature)))")
    var magenta = ImageSettings(); magenta.tint = 60
    let tinted = analyzer.averageColor(of: FrameProcessor.adjust(source, magenta, FrameProcessor.geometry(source: source.extent.size, settings: magenta)))!
    check(tinted.y < (tinted.x + tinted.z) / 2, "positive tint pushes toward magenta")

    // Library coding is forward compatible.
    let old = #"{"profiles":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Old","created":"2026-01-01T00:00:00Z","image":{"zoom":2}}]}"#
    let library = try JSONDecoder.camDeck.decode(ProfileLibrary.self, from: Data(old.utf8))
    check(library.profiles.first?.image?.zoom == 2 && library.profiles.first?.image?.contrast == 1, "older library files still load")

    print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) failed.")
    if failures > 0 { exit(1) }
}

// MARK: - Entry point

let arguments = Array(CommandLine.arguments.dropFirst())
let (positional, cameraSelector) = options(arguments)

do {
    switch positional.first {
    case "list":
        list()
    case "controls":
        controls(try uvcCamera(cameraSelector))
    case "get":
        guard positional.count >= 2 else { throw CLIError("Usage: camdeckctl get CONTROL") }
        let device = try uvcCamera(cameraSelector)
        let spec = try control(positional[1])
        guard device.supports(spec) else { throw CLIError("\(device.productName) doesn't support \(spec.id).") }
        let reading = try device.read(spec)
        print("\(spec.id) = \(reading.current.map(String.init).joined(separator: " ")) (\(describe(spec, reading)))")
    case "set":
        guard positional.count >= 3 else { throw CLIError("Usage: camdeckctl set CONTROL VALUE") }
        let device = try uvcCamera(cameraSelector)
        let spec = try control(positional[1])
        guard device.supports(spec) else { throw CLIError("\(device.productName) doesn't support \(spec.id).") }
        let reading = try device.read(spec)
        let value = try parseValue(Array(positional.dropFirst(2)), for: spec, reading: reading)
        try device.write(spec, value)
        let updated = try device.read(spec)
        print("\(spec.id) = \(updated.current.map(String.init).joined(separator: " ")) (\(describe(spec, updated)))")
        if updated.disabledByAutomaticMode { print("Note: an automatic mode currently controls \(spec.id).") }
    case "zoom":
        guard positional.count >= 2 else { throw CLIError("Usage: camdeckctl zoom in|out|reset|VALUE") }
        try zoom(try uvcCamera(cameraSelector), positional[1])
    case "reset":
        let device = try uvcCamera(cameraSelector)
        let failures = device.resetToDefaults()
        print(failures.isEmpty ? "Restored factory defaults on \(device.productName)." : "Restored defaults with errors: \(failures)")
    case "dump":
        let device = try uvcCamera(cameraSelector)
        let data = try JSONEncoder.camDeck.encode(device.snapshot())
        print(String(decoding: data, as: UTF8.self))
    case "apply":
        guard positional.count >= 2 else { throw CLIError("Usage: camdeckctl apply FILE.json") }
        let values = try JSONDecoder().decode([String: [Int]].self, from: Data(contentsOf: URL(fileURLWithPath: positional[1])))
        let device = try uvcCamera(cameraSelector)
        let failures = device.apply(values)
        print(failures.isEmpty ? "Applied \(values.count) values." : "Applied with errors: \(failures)")
    case "profiles":
        let library = ProfileLibrary.load()
        if library.profiles.isEmpty { print("No profiles saved yet. Create them in the CamDeck app.") }
        for profile in library.profiles {
            print("\(profile.name) — \(profile.contentsSummary)\(profile.cameraName.map { " · \($0)" } ?? "")")
        }
    case "profile":
        guard positional.count >= 2 else { throw CLIError("Usage: camdeckctl profile NAME") }
        let name = positional.dropFirst().joined(separator: " ")
        guard let profile = ProfileLibrary.load().profile(named: name) else { throw CLIError("No profile named “\(name)”.") }
        guard let hardware = profile.hardware, !hardware.isEmpty else {
            throw CLIError("“\(profile.name)” has no camera hardware settings (its image settings only apply inside CamDeck).")
        }
        let device = try uvcCamera(cameraSelector)
        let failures = device.apply(hardware)
        print(failures.isEmpty ? "Applied “\(profile.name)” to \(device.productName)." : "Applied with errors: \(failures)")
    case "formats":
        formats(try avCamera(cameraSelector))
    case "xu":
        inspectExtensionUnits(try uvcCamera(cameraSelector))
    case "selftest":
        try selftest()
    case "help", "-h", "--help", nil:
        print(usage)
    default:
        throw CLIError("Unknown command “\(positional[0])”.\n\n\(usage)")
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}

import CUVC
import Foundation

/// A request that failed on the USB control pipe.
public struct UVCError: Error, LocalizedError, CustomStringConvertible, Sendable {
    public let code: Int32
    public let operation: String

    public var isStall: Bool { UInt32(bitPattern: code) == 0xE000_404F }
    public var errorDescription: String? { "\(operation) failed: \(String(cString: CUVCErrorString(code)))" }
    public var description: String { errorDescription ?? operation }
}

public enum UVCRequest: UInt8, Sendable {
    case setCur = 0x01
    case getCur = 0x81
    case getMin = 0x82
    case getMax = 0x83
    case getRes = 0x84
    case getLen = 0x85
    case getInfo = 0x86
    case getDef = 0x87

    var label: String {
        switch self {
        case .setCur: "SET_CUR"
        case .getCur: "GET_CUR"
        case .getMin: "GET_MIN"
        case .getMax: "GET_MAX"
        case .getRes: "GET_RES"
        case .getLen: "GET_LEN"
        case .getInfo: "GET_INFO"
        case .getDef: "GET_DEF"
        }
    }
}

public struct UVCExtensionUnit: Hashable, Sendable {
    public let unitID: UInt8
    public let guid: String
    public let controlCount: Int
    public let controlBitmap: [UInt8]

    /// Selectors (1-based) the unit advertises in its bmControls bitmap.
    public var advertisedSelectors: [UInt8] {
        var selectors: [UInt8] = []
        for (byteIndex, byte) in controlBitmap.enumerated() {
            for bit in 0..<8 where byte & (1 << bit) != 0 {
                selectors.append(UInt8(byteIndex * 8 + bit + 1))
            }
        }
        return selectors
    }
}

/// One USB Video Class camera, addressed through its VideoControl interface.
/// All requests are synchronous; call them off the main thread.
public final class UVCDevice: @unchecked Sendable, Identifiable {
    private let handle: OpaquePointer

    public let vendorID: UInt16
    public let productID: UInt16
    public let locationID: UInt32
    public let firmwareVersion: UInt16
    public let uvcVersion: UInt16
    public let interfaceNumber: UInt8
    public let cameraTerminalID: UInt8
    public let processingUnitID: UInt8
    public let encodingUnitID: UInt8
    public let cameraControlBitmap: UInt32
    public let processingControlBitmap: UInt32
    public let maxMultiplier: UInt16
    public let objectiveFocalLength: ClosedRange<Int>
    public let descriptorSource: Int
    public let productName: String
    public let vendorName: String
    public let serialNumber: String
    public let extensionUnits: [UVCExtensionUnit]

    public var id: String { String(format: "%08x-%04x-%04x", locationID, vendorID, productID) }
    public var usbID: String { String(format: "%04x:%04x", vendorID, productID) }
    public var uvcVersionString: String { String(format: "%x.%02x", uvcVersion >> 8, uvcVersion & 0xFF) }
    /// bcdDevice as "major.minor" when it is valid BCD, raw hex otherwise (common on cheap cameras).
    public var firmwareString: String {
        let nibbles = (0..<4).map { (firmwareVersion >> ($0 * 4)) & 0xF }
        guard nibbles.allSatisfy({ $0 <= 9 }) else { return String(format: "0x%04X", firmwareVersion) }
        return String(format: "%x.%02x", firmwareVersion >> 8, firmwareVersion & 0xFF)
    }

    private init(handle: OpaquePointer) {
        self.handle = handle
        let info = CUVCDeviceGetInfo(handle)!.pointee
        vendorID = info.vendorID
        productID = info.productID
        locationID = info.locationID
        firmwareVersion = info.bcdDevice
        uvcVersion = info.bcdUVC
        interfaceNumber = info.interfaceNumber
        cameraTerminalID = info.cameraTerminalID
        processingUnitID = info.processingUnitID
        encodingUnitID = info.encodingUnitID
        cameraControlBitmap = info.cameraControls
        processingControlBitmap = info.processingControls
        maxMultiplier = info.maxMultiplier
        let focalMin = Int(info.objectiveFocalLengthMin)
        objectiveFocalLength = focalMin...max(focalMin, Int(info.objectiveFocalLengthMax))
        descriptorSource = Int(info.descriptorSource)
        productName = Self.string(info.productName)
        vendorName = Self.string(info.vendorName)
        serialNumber = Self.string(info.serialNumber)

        var units: [UVCExtensionUnit] = []
        withUnsafePointer(to: info.extensionUnits) { tuple in
            tuple.withMemoryRebound(to: CUVCExtensionUnit.self, capacity: Int(CUVC_MAX_EXTENSION_UNITS)) { pointer in
                for index in 0..<Int(info.extensionUnitCount) {
                    let unit = pointer[index]
                    let guid = withUnsafeBytes(of: unit.guid) { Array($0) }
                    let bitmap = withUnsafeBytes(of: unit.controls) { Array($0.prefix(Int(unit.controlSize))) }
                    units.append(UVCExtensionUnit(unitID: unit.unitID, guid: Self.formatGUID(guid),
                                                  controlCount: Int(unit.numControls), controlBitmap: bitmap))
                }
            }
        }
        extensionUnits = units
    }

    deinit { CUVCDeviceClose(handle) }

    /// Enumerates every UVC camera currently attached.
    public static func all() -> [UVCDevice] {
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let count = CUVCCopyDevices(&list)
        defer { free(list) }
        guard let list else { return [] }
        return (0..<count).compactMap { list[$0].map(UVCDevice.init(handle:)) }
    }

    // MARK: Raw requests

    public func request(_ request: UVCRequest, unit: UInt8, selector: UInt8, length: Int) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: length)
        var transferred: UInt16 = 0
        let result = buffer.withUnsafeMutableBytes {
            CUVCDeviceRequest(handle, request.rawValue, unit, selector, $0.baseAddress, UInt16(length), &transferred)
        }
        guard result == 0 else {
            throw UVCError(code: result, operation: "\(request.label) unit \(unit) selector \(selector)")
        }
        return buffer
    }

    public func setCurrent(unit: UInt8, selector: UInt8, bytes: [UInt8]) throws {
        var buffer = bytes
        var transferred: UInt16 = 0
        let result = buffer.withUnsafeMutableBytes {
            CUVCDeviceRequest(handle, UVCRequest.setCur.rawValue, unit, selector, $0.baseAddress, UInt16(bytes.count), &transferred)
        }
        guard result == 0 else {
            throw UVCError(code: result, operation: "SET_CUR unit \(unit) selector \(selector)")
        }
    }

    // MARK: Catalog controls

    public func unitID(for spec: UVCControlSpec) -> UInt8 {
        spec.unit == .cameraTerminal ? cameraTerminalID : processingUnitID
    }

    public func supports(_ spec: UVCControlSpec) -> Bool {
        let unit = unitID(for: spec)
        let bitmap = spec.unit == .cameraTerminal ? cameraControlBitmap : processingControlBitmap
        return unit != 0 && bitmap & (1 << UInt32(spec.bit)) != 0
    }

    /// The catalog controls this camera advertises, in catalog order.
    public var supportedControls: [UVCControlSpec] { UVCControlCatalog.all.filter(supports) }

    public func read(_ spec: UVCControlSpec) throws -> UVCControlReading {
        let unit = unitID(for: spec)
        // GET_INFO is optional on some cheap cameras; assume GET+SET when it fails.
        let info = (try? request(.getInfo, unit: unit, selector: spec.selector, length: 1).first) ?? 0x03
        let current = spec.decode(try request(.getCur, unit: unit, selector: spec.selector, length: spec.length))
        func optional(_ kind: UVCRequest) -> [Int]? {
            (try? request(kind, unit: unit, selector: spec.selector, length: spec.length)).map(spec.decode)
        }
        return UVCControlReading(info: info, minimum: optional(.getMin), maximum: optional(.getMax),
                                 resolution: optional(.getRes), defaultValue: optional(.getDef), current: current)
    }

    public func readCurrent(_ spec: UVCControlSpec) throws -> [Int] {
        spec.decode(try request(.getCur, unit: unitID(for: spec), selector: spec.selector, length: spec.length))
    }

    public func readInfo(_ spec: UVCControlSpec) throws -> UInt8 {
        try request(.getInfo, unit: unitID(for: spec), selector: spec.selector, length: 1).first ?? 0
    }

    public func write(_ spec: UVCControlSpec, _ value: [Int]) throws {
        try setCurrent(unit: unitID(for: spec), selector: spec.selector, bytes: spec.encode(value))
    }

    // MARK: Bulk operations

    /// Reads the current value of every supported, settable control.
    public func snapshot() -> [String: [Int]] {
        var values: [String: [Int]] = [:]
        for spec in supportedControls where spec.isPersistable {
            if let value = try? readCurrent(spec) { values[spec.id] = value }
        }
        return values
    }

    /// Writes a set of values in a safe order: automatic modes first, then the
    /// manual values they govern (skipped while their automatic mode stays on).
    /// Values that already match the camera are not rewritten.
    @discardableResult
    public func apply(_ values: [String: [Int]]) -> [String: Error] {
        var failures: [String: Error] = [:]
        let specs = supportedControls.filter { values[$0.id] != nil && $0.isPersistable }
        let ordered = specs.filter(\.isAutomation) + specs.filter { !$0.isAutomation }

        for spec in ordered {
            guard let wanted = values[spec.id] else { continue }
            if let governor = spec.governedBy.flatMap(UVCControlCatalog.spec(id:)), supports(governor) {
                let governorValue = values[governor.id] ?? (try? readCurrent(governor))
                if let governorValue, UVCControlCatalog.isAutomatic(governor, value: governorValue, governing: spec) { continue }
            }
            do {
                if let current = try? readCurrent(spec), current == wanted { continue }
                try write(spec, wanted)
            } catch {
                failures[spec.id] = error
            }
        }
        return failures
    }

    /// Restores every supported control to the camera's factory default.
    @discardableResult
    public func resetToDefaults() -> [String: Error] {
        var defaults: [String: [Int]] = [:]
        for spec in supportedControls where spec.isPersistable {
            if let value = try? request(.getDef, unit: unitID(for: spec), selector: spec.selector, length: spec.length) {
                defaults[spec.id] = spec.decode(value)
            }
        }
        return apply(defaults)
    }

    // MARK: Extension units (read-only)

    public struct ExtensionControlDump: Sendable, Hashable {
        public let selector: UInt8
        public let length: Int?
        public let info: UInt8?
        public let current: [UInt8]?
    }

    /// Reads (never writes) what an extension unit's controls report.
    /// Vendor controls are undocumented, so CamDeck only ever inspects them.
    public func inspect(_ unit: UVCExtensionUnit) -> [ExtensionControlDump] {
        let selectors = unit.advertisedSelectors.isEmpty ? (1...UInt8(max(1, min(unit.controlCount, 32)))).map { $0 } : unit.advertisedSelectors
        return selectors.map { selector in
            let lengthBytes = try? request(.getLen, unit: unit.unitID, selector: selector, length: 2)
            let length = lengthBytes.map { Int($0[0]) | Int($0[1]) << 8 }
            let info = try? request(.getInfo, unit: unit.unitID, selector: selector, length: 1).first
            var current: [UInt8]?
            if let length, length > 0, length <= 64 {
                current = try? request(.getCur, unit: unit.unitID, selector: selector, length: length)
            }
            return ExtensionControlDump(selector: selector, length: length, info: info, current: current)
        }
    }

    // MARK: Helpers

    private static func string<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// UVC stores GUIDs in Microsoft's mixed-endian layout.
    static func formatGUID(_ b: [UInt8]) -> String {
        guard b.count == 16 else { return "" }
        let hex = { (bytes: [UInt8]) in bytes.map { String(format: "%02X", $0) }.joined() }
        return "\(hex([b[3], b[2], b[1], b[0]]))-\(hex([b[5], b[4]]))-\(hex([b[7], b[6]]))-\(hex(Array(b[8...9])))-\(hex(Array(b[10...15])))"
    }
}

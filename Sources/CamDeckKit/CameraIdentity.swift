import Foundation

/// The USB identity AVFoundation encodes in a UVC camera's unique and model IDs.
public struct USBIdentity: Hashable, Sendable {
    public var locationID: UInt32?
    public var vendorID: UInt16
    public var productID: UInt16

    public init(locationID: UInt32?, vendorID: UInt16, productID: UInt16) {
        self.locationID = locationID
        self.vendorID = vendorID
        self.productID = productID
    }

    /// Parses AVFoundation's identifiers for a UVC camera:
    /// uniqueID "0x11000002462f828" is the USB location ID followed by VID and PID (4 hex digits each);
    /// modelID "UVC Camera VendorID_9314 ProductID_63528" carries the same VID/PID in decimal.
    public init?(uniqueID: String, modelID: String) {
        var location: UInt32?
        var vendor: UInt16?
        var product: UInt16?

        if uniqueID.lowercased().hasPrefix("0x") {
            let hex = uniqueID.dropFirst(2)
            if hex.count > 8, hex.allSatisfy(\.isHexDigit) {
                let tail = hex.suffix(8)
                vendor = UInt16(tail.prefix(4), radix: 16)
                product = UInt16(tail.suffix(4), radix: 16)
                location = UInt32(hex.dropLast(8), radix: 16)
            }
        }

        func number(after marker: String) -> Int? {
            guard let range = modelID.range(of: marker) else { return nil }
            return Int(modelID[range.upperBound...].prefix(while: \.isNumber))
        }
        if let v = number(after: "VendorID_"), let p = number(after: "ProductID_"),
           let v16 = UInt16(exactly: v), let p16 = UInt16(exactly: p) {
            // If the two IDs disagree the unique ID wasn't in the expected layout, so its location is unreliable.
            if let vendor, let product, vendor != v16 || product != p16 { location = nil }
            vendor = v16
            product = p16
        }

        guard let vendor, let product else { return nil }
        self.init(locationID: location, vendorID: vendor, productID: product)
    }
}

public enum CameraMatcher {
    /// Finds the UVC control interface that belongs to an AVFoundation camera.
    public static func match(uniqueID: String, modelID: String, name: String, among devices: [UVCDevice]) -> UVCDevice? {
        if let identity = USBIdentity(uniqueID: uniqueID, modelID: modelID) {
            let sameModel = devices.filter { $0.vendorID == identity.vendorID && $0.productID == identity.productID }
            if let location = identity.locationID, let exact = sameModel.first(where: { $0.locationID == location }) {
                return exact
            }
            if sameModel.count == 1 { return sameModel[0] }
            if let named = sameModel.first(where: { $0.productName == name }) { return named }
            if let first = sameModel.first { return first }
        }
        let named = devices.filter { !$0.productName.isEmpty && $0.productName == name }
        return named.count == 1 ? named[0] : nil
    }

    /// A key that survives replugging into another port: VID, PID and serial number.
    public static func stableKey(for device: UVCDevice) -> String {
        var key = "usb:\(device.usbID)"
        if !device.serialNumber.isEmpty { key += ":\(device.serialNumber)" }
        return key
    }
}

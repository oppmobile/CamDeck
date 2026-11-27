import Foundation

/// A capture format choice that can be matched against any camera's format list.
public struct FormatSpec: Codable, Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var frameRate: Double
    public var pixelFormat: String?

    public init(width: Int, height: Int, frameRate: Double, pixelFormat: String?) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.pixelFormat = pixelFormat
    }

    public var label: String {
        let fps = frameRate.rounded() == frameRate ? String(Int(frameRate)) : String(format: "%.2f", frameRate)
        return "\(width)×\(height) @ \(fps) fps"
    }
}

public struct CameraProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// nil means the profile can be applied to any camera.
    public var cameraKey: String?
    public var cameraName: String?
    public var hardware: [String: [Int]]?
    public var format: FormatSpec?
    public var image: ImageSettings?
    public var created: Date

    public init(id: UUID = UUID(), name: String, cameraKey: String?, cameraName: String?,
                hardware: [String: [Int]]?, format: FormatSpec?, image: ImageSettings?, created: Date = Date()) {
        self.id = id
        self.name = name
        self.cameraKey = cameraKey
        self.cameraName = cameraName
        self.hardware = hardware
        self.format = format
        self.image = image
        self.created = created
    }

    public var contentsSummary: String {
        var parts: [String] = []
        if let hardware, !hardware.isEmpty { parts.append("Camera") }
        if format != nil { parts.append("Format") }
        if image != nil { parts.append("Image") }
        return parts.isEmpty ? "Empty" : parts.joined(separator: " · ")
    }
}

public enum ConnectAction: String, Codable, CaseIterable, Sendable, Identifiable {
    case restoreLast
    case applyProfile
    case nothing

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .restoreLast: "Restore last settings"
        case .applyProfile: "Apply default profile"
        case .nothing: "Leave the camera as it is"
        }
    }
}

/// Everything CamDeck remembers, stored as JSON in Application Support so the CLI can read it too.
public struct ProfileLibrary: Codable, Sendable {
    public var profiles: [CameraProfile] = []
    public var defaultProfile: [String: UUID] = [:]
    public var connectAction: [String: ConnectAction] = [:]
    public var lastHardware: [String: [String: [Int]]] = [:]
    public var lastImage: [String: ImageSettings] = [:]
    public var lastFormat: [String: FormatSpec] = [:]

    public init() {}

    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CamDeck", isDirectory: true)
    }

    public static var fileURL: URL { directory.appendingPathComponent("library.json") }

    public static func load(from url: URL = fileURL) -> ProfileLibrary {
        guard let data = try? Data(contentsOf: url) else { return ProfileLibrary() }
        return (try? JSONDecoder.camDeck.decode(ProfileLibrary.self, from: data)) ?? ProfileLibrary()
    }

    public func save(to url: URL = fileURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder.camDeck.encode(self).write(to: url, options: .atomic)
    }

    public func profiles(for cameraKey: String?) -> [CameraProfile] {
        profiles.filter { $0.cameraKey == nil || $0.cameraKey == cameraKey }
    }

    public func profile(named name: String) -> CameraProfile? {
        profiles.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    public func action(for cameraKey: String) -> ConnectAction {
        connectAction[cameraKey] ?? (defaultProfile[cameraKey] != nil ? .applyProfile : .restoreLast)
    }

    private enum CodingKeys: String, CodingKey {
        case profiles, defaultProfile, connectAction, lastHardware, lastImage, lastFormat
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        profiles = (try? c.decodeIfPresent([CameraProfile].self, forKey: .profiles)) ?? []
        defaultProfile = (try? c.decodeIfPresent([String: UUID].self, forKey: .defaultProfile)) ?? [:]
        connectAction = (try? c.decodeIfPresent([String: ConnectAction].self, forKey: .connectAction)) ?? [:]
        lastHardware = (try? c.decodeIfPresent([String: [String: [Int]]].self, forKey: .lastHardware)) ?? [:]
        lastImage = (try? c.decodeIfPresent([String: ImageSettings].self, forKey: .lastImage)) ?? [:]
        lastFormat = (try? c.decodeIfPresent([String: FormatSpec].self, forKey: .lastFormat)) ?? [:]
    }
}

/// The file format for exported profiles.
public struct ProfileExport: Codable, Sendable {
    public var app = "CamDeck"
    public var version = 1
    public var profiles: [CameraProfile]

    public init(profiles: [CameraProfile]) { self.profiles = profiles }
}

extension JSONEncoder {
    public static var camDeck: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    public static var camDeck: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

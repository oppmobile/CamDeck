import AVFoundation
import Foundation

enum SnapshotFormat: String, CaseIterable, Identifiable {
    case png, jpeg, heic
    var id: String { rawValue }
    var label: String { rawValue.uppercased() }
    var fileExtension: String { self == .jpeg ? "jpg" : rawValue }
}

enum VideoCodec: String, CaseIterable, Identifiable {
    case h264, hevc
    var id: String { rawValue }
    var label: String { self == .h264 ? "H.264 (most compatible)" : "HEVC (smaller files)" }
    var avCodec: AVVideoCodecType { self == .h264 ? .h264 : .hevc }
}

/// App preferences stored in UserDefaults. Views bind to the same keys with @AppStorage.
enum Preferences {
    enum Key {
        static let showDockIcon = "showDockIcon"
        static let globalHotkeys = "globalHotkeys"
        static let showHUD = "showHUD"
        static let smoothZoom = "smoothZoom"
        static let reapplyWhenInUse = "reapplyWhenInUse"
        static let enforceWhileInUse = "enforceWhileInUse"
        static let snapshotFormat = "snapshotFormat"
        static let copySnapshot = "copySnapshotToClipboard"
        static let videoCodec = "videoCodec"
        static let recordAudio = "recordAudio"
        static let microphoneID = "microphoneID"
        static let saveFolder = "saveFolder"
        static let lastCameraID = "lastCameraID"
        static let viewOptions = "viewOptions"
    }

    private static var defaults: UserDefaults { .standard }

    static func registerDefaults() {
        defaults.register(defaults: [
            Key.showDockIcon: true,
            Key.globalHotkeys: true,
            Key.showHUD: true,
            Key.smoothZoom: true,
            Key.reapplyWhenInUse: true,
            Key.enforceWhileInUse: false,
            Key.snapshotFormat: SnapshotFormat.png.rawValue,
            Key.copySnapshot: false,
            Key.videoCodec: VideoCodec.h264.rawValue,
            Key.recordAudio: true,
        ])
    }

    static var showDockIcon: Bool { defaults.bool(forKey: Key.showDockIcon) }
    static var globalHotkeys: Bool { defaults.bool(forKey: Key.globalHotkeys) }
    static var showHUD: Bool { defaults.bool(forKey: Key.showHUD) }
    static var smoothZoom: Bool { defaults.bool(forKey: Key.smoothZoom) }
    static var reapplyWhenInUse: Bool { defaults.bool(forKey: Key.reapplyWhenInUse) }
    static var enforceWhileInUse: Bool { defaults.bool(forKey: Key.enforceWhileInUse) }
    static var copySnapshot: Bool { defaults.bool(forKey: Key.copySnapshot) }
    static var recordAudio: Bool { defaults.bool(forKey: Key.recordAudio) }
    static var snapshotFormat: SnapshotFormat { SnapshotFormat(rawValue: defaults.string(forKey: Key.snapshotFormat) ?? "") ?? .png }
    static var videoCodec: VideoCodec { VideoCodec(rawValue: defaults.string(forKey: Key.videoCodec) ?? "") ?? .h264 }
    static var microphoneID: String? { defaults.string(forKey: Key.microphoneID).flatMap { $0.isEmpty ? nil : $0 } }

    static var lastCameraID: String? {
        get { defaults.string(forKey: Key.lastCameraID) }
        set { defaults.set(newValue, forKey: Key.lastCameraID) }
    }

    /// A custom output folder, or nil for ~/Pictures/CamDeck and ~/Movies/CamDeck.
    static var saveFolder: URL? {
        get { defaults.string(forKey: Key.saveFolder).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) } }
        set { defaults.set(newValue?.path, forKey: Key.saveFolder) }
    }

    static func folder(for kind: FileManager.SearchPathDirectory) -> URL {
        if let custom = saveFolder { return custom }
        let base = FileManager.default.urls(for: kind, in: .userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent("CamDeck", isDirectory: true)
    }
}

/// How the preview is drawn. Persisted as JSON in UserDefaults.
struct ViewOptions: Codable, Equatable {
    var fill = false
    var grid = false
    var centerMark = false
    var safeAreas = false
    var aspectGuide: String?
    var histogram = true
    var stats = true

    static func load() -> ViewOptions {
        guard let data = UserDefaults.standard.data(forKey: Preferences.Key.viewOptions),
              let options = try? JSONDecoder().decode(ViewOptions.self, from: data) else { return ViewOptions() }
        return options
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Preferences.Key.viewOptions) }
    }
}

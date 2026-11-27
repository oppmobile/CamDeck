#if DEBUG
import AppKit

/// Debug builds only: CAMDECK_UI_SNAPSHOT=/some/folder renders the main window once per
/// inspector tab to PNG files and quits. The camera is never opened in this mode.
enum DebugSnapshots {
    static var folder: String? { ProcessInfo.processInfo.environment["CAMDECK_UI_SNAPSHOT"] }
    static var isActive: Bool { folder != nil }

    static func run() {
        guard let folder else { return }
        let model = AppModel.shared
        var delay = 3.0
        for tab in InspectorTab.allCases {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { model.inspectorTab = tab }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 1.5) { capture(to: "\(folder)/\(tab.rawValue).png") }
            delay += 2.2
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { NSApp.terminate(nil) }
    }

    private static func capture(to path: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 600 }),
              let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
#endif

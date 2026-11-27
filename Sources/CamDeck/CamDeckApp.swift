import AppKit
import SwiftUI

@main
struct CamDeckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("CamDeck", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 960, minHeight: 600)
        }
        .defaultSize(width: 1280, height: 800)
        .commands { CameraCommands(model: model) }

        MenuBarExtra {
            MenuBarView().environment(model)
        } label: {
            Image(systemName: model.menuBarSymbol)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView().environment(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        Preferences.registerDefaults()
        NSApp.setActivationPolicy(Preferences.showDockIcon ? .regular : .accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppModel.shared.start()
    }

    /// Closing the window keeps CamDeck in the menu bar so automation keeps working.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.shutdown()
    }
}

struct CameraCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Camera") {
            Button(model.previewEnabled ? "Stop Preview" : "Start Preview") { model.togglePreview() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button("Take Snapshot") { model.takeSnapshot() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Button(model.engine.status.isRecording ? "Stop Recording" : "Start Recording") { model.toggleRecording() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Button("Zoom In") { model.zoomStep(1) }
                .keyboardShortcut("=", modifiers: .command)
            Button("Zoom Out") { model.zoomStep(-1) }
                .keyboardShortcut("-", modifiers: .command)
            Button("Reset Zoom & Framing") { model.resetZoom() }
                .keyboardShortcut("0", modifiers: .command)
            Divider()
            Button("Pan Left") { model.panStep(dx: -1, dy: 0) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("Pan Right") { model.panStep(dx: 1, dy: 0) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Tilt Up") { model.panStep(dx: 0, dy: 1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button("Tilt Down") { model.panStep(dx: 0, dy: -1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Divider()
            Button("Auto Enhance") { model.autoEnhance() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            Button(model.compareOriginal ? "Show Adjusted Image" : "Compare with Original") { model.compareOriginal.toggle() }
                .keyboardShortcut("k", modifiers: .command)
            Divider()
            Button("Rescan Cameras") { model.refreshCameras() }
        }
    }
}

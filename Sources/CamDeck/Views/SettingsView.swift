import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            CaptureSettings().tabItem { Label("Capture", systemImage: "camera") }
            ShortcutSettings().tabItem { Label("Shortcuts", systemImage: "keyboard") }
        }
        .frame(width: 500)
        .padding(.vertical, 4)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Preferences.Key.showDockIcon) private var showDockIcon = true
    @AppStorage(Preferences.Key.smoothZoom) private var smoothZoom = true
    @AppStorage(Preferences.Key.reapplyWhenInUse) private var reapplyWhenInUse = true
    @AppStorage(Preferences.Key.enforceWhileInUse) private var enforceWhileInUse = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            loginError = nil
                        } catch {
                            loginError = error.localizedDescription
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.orange) }
                Toggle("Show in Dock", isOn: $showDockIcon)
                    .onChange(of: showDockIcon) { _, show in
                        NSApp.setActivationPolicy(show ? .regular : .accessory)
                        if !show { NSApp.activate(ignoringOtherApps: true) }
                    }
                Toggle("Smooth zoom transitions", isOn: $smoothZoom)
            } footer: {
                FormFooter("CamDeck keeps running in the menu bar when its window is closed, so profiles and automation stay active.")
            }
            Section("Automation") {
                Toggle("Re-apply settings when another app starts using the camera", isOn: $reapplyWhenInUse)
                Toggle("Keep settings locked while the camera is in use", isOn: $enforceWhileInUse)
            }
        }
        .formStyle(.grouped)
    }
}

private struct CaptureSettings: View {
    @AppStorage(Preferences.Key.snapshotFormat) private var snapshotFormat = SnapshotFormat.png.rawValue
    @AppStorage(Preferences.Key.copySnapshot) private var copySnapshot = false
    @AppStorage(Preferences.Key.videoCodec) private var videoCodec = VideoCodec.h264.rawValue
    @AppStorage(Preferences.Key.recordAudio) private var recordAudio = true
    @AppStorage(Preferences.Key.microphoneID) private var microphoneID = ""
    @AppStorage(Preferences.Key.saveFolder) private var saveFolder = ""

    private var microphones: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
    }

    var body: some View {
        Form {
            Section("Snapshots") {
                Picker("Format", selection: $snapshotFormat) {
                    ForEach(SnapshotFormat.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Toggle("Also copy to the clipboard", isOn: $copySnapshot)
            }
            Section("Recordings") {
                Picker("Video codec", selection: $videoCodec) {
                    ForEach(VideoCodec.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Toggle("Record sound", isOn: $recordAudio)
                Picker("Microphone", selection: $microphoneID) {
                    Text("System default").tag("")
                    ForEach(microphones, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                }
                .disabled(!recordAudio)
            }
            Section {
                LabeledContent("Save to") {
                    Text(saveFolder.isEmpty ? "Pictures/CamDeck and Movies/CamDeck" : (saveFolder as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack {
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK, let url = panel.url { saveFolder = url.path }
                    }
                    Button("Use Default") { saveFolder = "" }.disabled(saveFolder.isEmpty)
                    Spacer()
                    Button("Show in Finder") {
                        let folder = Preferences.folder(for: .picturesDirectory)
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(folder)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct ShortcutSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Preferences.Key.globalHotkeys) private var globalHotkeys = true
    @AppStorage(Preferences.Key.showHUD) private var showHUD = true

    var body: some View {
        Form {
            Section {
                Toggle("Global shortcuts", isOn: $globalHotkeys)
                    .onChange(of: globalHotkeys) { _, _ in model.updateHotkeys() }
                Toggle("Show an on-screen confirmation", isOn: $showHUD)
            } footer: {
                FormFooter("Global shortcuts work while your call app is in front. Hardware zoom applies to the call itself; on cameras without it, zoom changes CamDeck's own output only.")
            }
            Section("Shortcuts") {
                ForEach(Hotkeys.descriptions, id: \.keys) { item in
                    LabeledContent(item.action) { Text(item.keys).monospaced() }
                }
            }
            Section("In the CamDeck window") {
                LabeledContent("Zoom in / out / reset") { Text("⌘= ⌘− ⌘0").monospaced() }
                LabeledContent("Pan and tilt") { Text("⌥⌘ arrows").monospaced() }
                LabeledContent("Snapshot · Record · Preview") { Text("⇧⌘S ⇧⌘R ⇧⌘P").monospaced() }
                LabeledContent("Compare with original") { Text("⌘K").monospaced() }
            }
        }
        .formStyle(.grouped)
    }
}

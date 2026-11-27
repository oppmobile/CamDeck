import AppKit
import ServiceManagement
import SwiftUI

struct VirtualCameraPanel: View {
    @Environment(AppModel.self) private var model
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        let virtual = model.virtualCamera
        Form {
            Section {
                if virtual.hasExtensionInBundle || virtual.isAvailable {
                    StatusRow(state: virtual.installState, isLive: virtual.isConsumerActive, isAvailable: virtual.isAvailable)
                    actions(virtual)
                } else {
                    Label("Not included in this copy", systemImage: "circle.dashed")
                        .foregroundStyle(.secondary)
                        .font(.headline)
                    Note("CamDeck Camera needs Apple's Developer ID signing, so this build leaves it out. Build CamDeck with scripts/build-app.sh on a Mac with Xcode and an Apple Developer account to include it. Hardware settings you change here still apply in every app.")
                }
            } header: {
                Text("CamDeck Camera")
            } footer: {
                FormFooter("Choose “CamDeck Camera” as the camera in Zoom, Teams, Meet, FaceTime, OBS or any other app. It shows the selected camera with CamDeck's zoom, framing, Smart HDR and adjustments.")
            }

            if virtual.isAvailable {
                Section("Now sending") {
                    LabeledContent("Source camera", value: model.selected?.name ?? "—")
                    LabeledContent("Video app") {
                        Text(virtual.isConsumerActive ? "Live" : "Not in use").foregroundStyle(virtual.isConsumerActive ? .green : .secondary)
                    }
                    LabeledContent("Resolution requested") {
                        Text(virtual.requestedSize.width > 0 ? "\(Int(virtual.requestedSize.width)) × \(Int(virtual.requestedSize.height))" : "—")
                            .monospacedDigit()
                    }
                    LabeledContent("Framing") {
                        Text(model.image.aspect == .native ? "Cropped to fill the app's frame" : "Letterboxed to keep \(model.image.aspect.label)")
                    }
                    if virtual.isConsumerActive, model.engine.status.isRunning {
                        LabeledContent("Frame rate") { Text(String(format: "%.1f fps", model.engine.status.measuredFPS)).monospacedDigit() }
                    }
                }
            }

            Section {
                Toggle("Launch CamDeck at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        if enabled { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
            } header: {
                Text("Keep it ready")
            } footer: {
                FormFooter("CamDeck has to be running (the menu bar is enough) to send video. When a call app opens CamDeck Camera, CamDeck starts the real camera automatically, even with its window closed; otherwise the app shows a placeholder.")
            }

            Section("How it fits together") {
                Note("Zoom, framing, Smart HDR, image adjustments and the capture resolution you pick in CamDeck all reach the call app through CamDeck Camera.", symbol: "checkmark.circle")
                Note("The call app chooses its own output size (1080p, 720p or 480p); CamDeck renders straight to it.", symbol: "aspectratio")
                Note("Apple's video effects (Portrait, Studio Light, Reactions) still work on top, from Control Center in the call app.", symbol: "sparkles")
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func actions(_ virtual: VirtualCameraManager) -> some View {
        switch virtual.installState {
        case .wrongLocation:
            Note("macOS only installs camera extensions from apps in the Applications folder. Run scripts/build-app.sh --install, then open CamDeck from Applications.",
                 symbol: "folder.badge.questionmark")
        case .needsApproval:
            Note("Allow CamDeck in System Settings → General → Login Items & Extensions → Camera Extensions.", symbol: "hand.raised")
            Button("Open System Settings…", action: virtual.openSystemSettings)
        case .needsReboot:
            Note("Restart your Mac to finish installing CamDeck Camera.", symbol: "arrow.clockwise")
        case .installing:
            ProgressView().controlSize(.small)
        case .installed:
            if virtual.needsRelaunch {
                Note("macOS only shows a newly enabled camera to apps opened afterwards. Restart CamDeck to connect it.", symbol: "arrow.clockwise")
                Button(action: virtual.relaunch) { Label("Restart CamDeck", systemImage: "arrow.clockwise") }
                    .buttonStyle(.borderedProminent)
            }
            HStack {
                Button("Reinstall", action: virtual.install)
                Spacer()
                Button("Uninstall", role: .destructive, action: virtual.uninstall)
            }
        case .notInstalled, .unknown, .failed:
            if case .failed(let message) = virtual.installState {
                Note(message, symbol: "exclamationmark.triangle")
            }
            Button(action: virtual.install) { Label("Install CamDeck Camera", systemImage: "plus.circle") }
                .buttonStyle(.borderedProminent)
        }
    }
}

private struct StatusRow: View {
    let state: VirtualCameraManager.InstallState
    let isLive: Bool
    let isAvailable: Bool

    var body: some View {
        let (text, symbol, tint): (String, String, Color) = {
            if isLive { return ("Live in a video app", "dot.radiowaves.left.and.right", .green) }
            if isAvailable { return ("Installed and ready", "checkmark.circle.fill", .green) }
            switch state {
            case .installed: return ("Installed — restart CamDeck to connect", "checkmark.circle", .orange)
            case .installing: return ("Working…", "hourglass", .secondary)
            case .needsApproval: return ("Waiting for your approval", "hand.raised.fill", .orange)
            case .needsReboot: return ("Restart required", "arrow.clockwise.circle", .orange)
            case .wrongLocation: return ("Move CamDeck to Applications", "folder", .orange)
            case .failed: return ("Couldn't install", "exclamationmark.triangle.fill", .red)
            case .notInstalled, .unknown: return ("Not installed", "circle.dashed", .secondary)
            }
        }()
        Label(text, systemImage: symbol)
            .foregroundStyle(tint)
            .font(.headline)
    }
}

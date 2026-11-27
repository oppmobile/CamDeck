import AVFoundation
import CamDeckKit
import SwiftUI

/// Apple's system video effects. macOS turns them on per app, so this panel shows
/// their state for CamDeck and links to the system controls.
struct EffectsPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let camera = model.selected {
            // Effect state lives in AVFoundation class properties; refresh once a second.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                EffectsForm(camera: camera)
            }
        }
    }
}

private struct EffectsForm: View {
    @Environment(AppModel.self) private var model
    let camera: Camera

    var body: some View {
        let device = camera.device
        let format = device.activeFormat
        let status = model.engine.status
        Form {
            Section {
                Button { AVCaptureDevice.showSystemUserInterface(.videoEffects) } label: {
                    Label("Open Video Effects…", systemImage: "sparkles.rectangle.stack")
                }
            } footer: {
                FormFooter("macOS applies these effects separately in each app. Turn them on here for CamDeck, or open Control Center → Video Effects while your call app is in front.")
            }

            Section("Effects") {
                EffectRow(name: "Center Stage", symbol: "person.crop.square", supported: format.isCenterStageSupported,
                          enabled: AVCaptureDevice.isCenterStageEnabled, active: device.isCenterStageActive,
                          detail: "Keeps you framed as you move.") { enabled in
                    AVCaptureDevice.centerStageControlMode = .cooperative
                    AVCaptureDevice.isCenterStageEnabled = enabled
                }
                EffectRow(name: "Portrait", symbol: "person.and.background.dotted", supported: format.isPortraitEffectSupported,
                          enabled: AVCaptureDevice.isPortraitEffectEnabled, active: device.isPortraitEffectActive,
                          detail: "Blurs the background.")
                EffectRow(name: "Studio Light", symbol: "light.max", supported: format.isStudioLightSupported,
                          enabled: AVCaptureDevice.isStudioLightEnabled, active: device.isStudioLightActive,
                          detail: "Brightens your face and dims the background.")
                if #available(macOS 15.0, *) {
                    EffectRow(name: "Backgrounds", symbol: "photo.on.rectangle", supported: format.isBackgroundReplacementSupported,
                              enabled: AVCaptureDevice.isBackgroundReplacementEnabled, active: device.isBackgroundReplacementActive,
                              detail: "Replaces the background with an image or color.")
                }
                if #available(macOS 26.2, *) {
                    EffectRow(name: "Edge Light", symbol: "rectangle.dashed", supported: format.isEdgeLightSupported,
                              enabled: AVCaptureDevice.isEdgeLightEnabled, active: AVCaptureDevice.isEdgeLightActive,
                              detail: "Lights your face with a glow around the screen.")
                }
                EffectRow(name: "Reactions", symbol: "hand.thumbsup", supported: format.reactionEffectsSupported,
                          enabled: AVCaptureDevice.reactionEffectsEnabled, active: device.canPerformReactionEffects,
                          detail: AVCaptureDevice.reactionEffectGesturesEnabled ? "Hand gestures trigger reactions." : "Gestures are off.")
            }

            if device.canPerformReactionEffects, !device.availableReactionTypes.isEmpty {
                Section("Trigger a reaction") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
                        ForEach(device.availableReactionTypes.sorted { $0.rawValue < $1.rawValue }, id: \.rawValue) { reaction in
                            Button { device.performEffect(for: reaction) } label: {
                                Image(systemName: reaction.systemImageName).font(.title3).frame(maxWidth: .infinity, minHeight: 28)
                            }
                            .help(reactionName(reaction))
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }

            if status.lowLightSupported {
                Section {
                    Picker("Low-light noise reduction", selection: Binding(
                        get: { status.lowLightAutomatic ? LowLightMode.automatic : (status.lowLightEnabled ? .on : .off) },
                        set: { model.engine.setLowLightNoiseReduction($0) })) {
                        ForEach(LowLightMode.allCases) { Text($0.label).tag($0) }
                    }
                } footer: {
                    FormFooter("Apple's temporal noise reduction for dim rooms, applied to CamDeck's stream.")
                }
            }

            if camera.kind == .continuity || device.companionDeskViewCamera != nil {
                Section("Continuity Camera") {
                    Button {
                        AVCaptureDeskViewApplication().present { error in
                            if let error { DispatchQueue.main.async { model.showToast(error.localizedDescription, symbol: "exclamationmark.triangle") } }
                        }
                    } label: {
                        Label("Open Desk View", systemImage: "rectangle.and.hand.point.up.left")
                    }
                }
            }

            Section {
                Button { AVCaptureDevice.showSystemUserInterface(.microphoneModes) } label: {
                    Label("Microphone Modes…", systemImage: "mic")
                }
            } footer: {
                FormFooter("Voice Isolation and Wide Spectrum for the microphone CamDeck records with.")
            }
        }
        .formStyle(.grouped)
    }

    private func reactionName(_ reaction: AVCaptureReactionType) -> String {
        switch reaction {
        case .thumbsUp: "Thumbs up"
        case .thumbsDown: "Thumbs down"
        case .balloons: "Balloons"
        case .heart: "Hearts"
        case .fireworks: "Fireworks"
        case .rain: "Rain"
        case .confetti: "Confetti"
        case .lasers: "Lasers"
        default: reaction.rawValue
        }
    }
}

private struct EffectRow: View {
    let name: String
    let symbol: String
    let supported: Bool
    let enabled: Bool
    let active: Bool
    let detail: String
    var toggle: ((Bool) -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 22).foregroundStyle(active ? .green : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                Text(supported ? detail : "Not available for this camera and format")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let toggle, supported {
                Toggle("", isOn: Binding(get: { enabled }, set: toggle)).labelsHidden().toggleStyle(.switch)
            } else {
                Text(!supported ? "—" : active ? "Active" : enabled ? "On" : "Off")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(active ? .green : .secondary)
            }
        }
    }
}

import AppKit
import CamDeckKit
import SwiftUI

/// The menu bar window: camera picker, zoom, quick toggles, profiles and a mirror.
struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "web.camera").font(.title3)
                Text("CamDeck").font(.headline)
                Spacer()
                if let camera = model.selected, camera.isInUseByOtherApp {
                    StatusPill(text: "In use", symbol: "dot.radiowaves.left.and.right", tint: .orange)
                }
            }

            if model.cameras.isEmpty {
                Text("No cameras connected.").foregroundStyle(.secondary)
            } else {
                Picker("Camera", selection: $model.selectedID) {
                    ForEach(model.cameras) { Text($0.name).tag(Optional($0.id)) }
                }
                .labelsHidden()
            }

            if let camera = model.selected {
                if model.mirrorVisible {
                    PreviewSurface(engine: model.engine, fill: true)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(model.hasHardwareZoom ? "Zoom" : "Digital zoom (CamDeck only)")
                        Spacer()
                        Text(model.zoomLabel).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    HStack(spacing: 6) {
                        Button { model.zoomStep(-1) } label: { Image(systemName: "minus") }
                            .buttonRepeatBehavior(.enabled)
                        Slider(value: Binding(get: { model.zoomPosition }, set: { model.setZoomPosition($0) }), in: 0...1)
                        Button { model.zoomStep(1) } label: { Image(systemName: "plus") }
                            .buttonRepeatBehavior(.enabled)
                        Button { model.resetZoom() } label: { Image(systemName: "arrow.uturn.backward") }
                            .help("Reset zoom")
                    }
                    .buttonStyle(.borderless)
                }

                if let hardware = camera.hardware, hardware.panTiltControl != nil {
                    HStack {
                        Text("Pan & tilt").font(.callout)
                        Spacer()
                        DirectionPad(move: { model.panStep(dx: $0, dy: $1) }, center: model.centerFraming)
                            .controlSize(.small)
                    }
                }

                if let hardware = camera.hardware {
                    QuickToggles(hardware: hardware)
                }

                let profiles = model.profilesForSelected
                if !profiles.isEmpty {
                    Divider()
                    Text("Profiles").font(.caption).foregroundStyle(.secondary)
                    FlowButtons(profiles: Array(profiles.prefix(9))) { model.applyProfile($0) }
                }
            }

            Divider()
            HStack {
                Toggle(isOn: $model.mirrorVisible) { Label("Mirror", systemImage: "person.crop.rectangle") }
                    .toggleStyle(.button)
                    .help("A quick look at yourself before a call")
                Spacer()
                Button("Open CamDeck") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Button { openSettings(); NSApp.activate(ignoringOtherApps: true) } label: { Image(systemName: "gearshape") }
                    .help("Settings")
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                    .help("Quit CamDeck")
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 330)
        .onDisappear { model.mirrorVisible = false }
    }
}

/// Switches for the camera's automatic modes, when it has them.
private struct QuickToggles: View {
    let hardware: HardwareModel

    var body: some View {
        let toggles: [(String, String)] = [
            ("whiteBalanceTemperatureAuto", "Auto white balance"),
            ("focusAuto", "Autofocus"),
            ("backlightCompensation", "Backlight compensation"),
            ("privacy", "Privacy shutter"),
        ]
        VStack(alignment: .leading, spacing: 6) {
            if let exposure = hardware.control("autoExposureMode") {
                let modes = exposure.reading.supportedExposureModes
                Toggle("Auto exposure", isOn: Binding(
                    get: { (exposure.value.first ?? 1) != AutoExposureMode.manual.rawValue },
                    set: { auto in
                        let mode: AutoExposureMode = !auto ? .manual
                            : (exposure.defaultValue?.first).flatMap(AutoExposureMode.init(rawValue:)).flatMap { $0 == .manual ? nil : $0 }
                            ?? (modes.contains(.aperturePriority) ? .aperturePriority : .auto)
                        hardware.set(exposure.id, [mode.rawValue])
                    }))
            }
            ForEach(toggles, id: \.0) { id, title in
                if let control = hardware.control(id) {
                    if case .toggle = control.spec.kind {
                        Toggle(title, isOn: Binding(get: { (control.value.first ?? 0) != 0 }, set: { hardware.set(id, [$0 ? 1 : 0]) }))
                    } else if let range = control.range {
                        // Backlight compensation is usually 0/1 but can be a range; treat "on" as the maximum.
                        Toggle(title, isOn: Binding(get: { (control.value.first ?? 0) > range.lowerBound },
                                                    set: { hardware.set(id, [$0 ? range.upperBound : range.lowerBound]) }))
                    }
                }
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }
}

private struct FlowButtons: View {
    let profiles: [CameraProfile]
    let action: (CameraProfile) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(profiles) { profile in
                Button { action(profile) } label: { Text(profile.name).lineLimit(1).frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }
}

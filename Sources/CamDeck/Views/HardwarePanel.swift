import AVFoundation
import CamDeckKit
import SwiftUI

struct HardwarePanel: View {
    @Environment(AppModel.self) private var model
    @State private var confirmReset = false

    var body: some View {
        if let camera = model.selected {
            if let hardware = camera.hardware {
                Form {
                    if !hardware.isLoaded {
                        Section { ProgressView("Reading \(camera.name)…") }
                    } else if hardware.controls.isEmpty {
                        Section { Note("This camera reports a UVC control interface but no standard controls.") }
                    }
                    ForEach(UVCControlGroup.allCases, id: \.self) { group in
                        let rows = hardware.controls(in: group).filter { !isInlineAutomation($0, in: hardware) }
                        if !rows.isEmpty {
                            Section {
                                ForEach(rows) { control in
                                    HardwareControlRow(hardware: hardware, control: control)
                                }
                            } header: {
                                Label(group.rawValue, systemImage: group.symbol)
                            }
                        }
                    }
                    if hardware.isLoaded {
                        Section {
                            HStack {
                                Button { hardware.refresh() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                                Spacer()
                                Button(role: .destructive) { confirmReset = true } label: {
                                    Label("Factory Defaults", systemImage: "arrow.counterclockwise")
                                }
                            }
                        } footer: {
                            FormFooter("These settings are stored in the camera, so they apply in every app. Many webcams forget them when unplugged — CamDeck restores them automatically (see Profiles).")
                        }
                    }
                }
                .formStyle(.grouped)
                .confirmationDialog("Restore \(camera.name) to its factory defaults?", isPresented: $confirmReset) {
                    Button("Restore Defaults", role: .destructive) {
                        hardware.resetToDefaults { hardware.onUserChange?() }
                    }
                } message: {
                    Text("Every hardware control goes back to the value the camera reports as its default.")
                }
            } else {
                SystemCameraControls(camera: camera)
            }
        }
    }

    /// Auto toggles render inline next to the slider they govern.
    private func isInlineAutomation(_ control: ControlState, in hardware: HardwareModel) -> Bool {
        guard control.spec.isAutomation, case .toggle = control.spec.kind else { return false }
        return hardware.controls.contains { $0.spec.governedBy == control.id }
    }
}

/// One UVC control, rendered according to its kind.
struct HardwareControlRow: View {
    let hardware: HardwareModel
    let control: ControlState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch control.spec.kind {
            case .range:
                rangeRow(component: 0, title: control.spec.name, symbol: control.spec.symbol)
            case .pair(let first, let second):
                rangeRow(component: 0, title: first, symbol: control.spec.symbol)
                rangeRow(component: 1, title: second, symbol: nil)
            case .toggle:
                Toggle(isOn: Binding(get: { (control.value.first ?? 0) != 0 }, set: { hardware.set(control.id, [$0 ? 1 : 0]) })) {
                    Label(control.spec.name, systemImage: control.spec.symbol)
                }
                .disabled(!hardware.isEditable(control))
            case .menu(let options):
                Picker(selection: Binding(get: { control.value.first ?? 0 }, set: { hardware.set(control.id, [$0]) })) {
                    ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
                } label: {
                    Label(control.spec.name, systemImage: control.spec.symbol)
                }
                .disabled(!hardware.isEditable(control))
            case .autoExposureMode:
                Picker(selection: Binding(get: { control.value.first ?? 1 }, set: { hardware.set(control.id, [$0]) })) {
                    ForEach(control.reading.supportedExposureModes, id: \.self) { Text($0.label).tag($0.rawValue) }
                } label: {
                    Label(control.spec.name, systemImage: control.spec.symbol)
                }
                .disabled(!control.canSet)
            }
            if let error = control.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        }
        .help(control.spec.help)
    }

    @ViewBuilder
    private func rangeRow(component: Int, title: String, symbol: String?) -> some View {
        let range = control.range(component) ?? 0...1
        let governor = control.spec.governedBy.flatMap(hardware.control)
        let autoToggle: AnyView? = governor.flatMap { governor in
            guard case .toggle = governor.spec.kind, component == 0 else { return nil }
            return AnyView(
                Toggle("Auto", isOn: Binding(get: { (governor.value.first ?? 0) != 0 }, set: { hardware.set(governor.id, [$0 ? 1 : 0]) }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .help(governor.spec.help)
            )
        }
        let isAuto = hardware.isAutomatic(control)
        SliderRow(
            title: isAuto && autoToggle == nil ? "\(title) (auto)" : title,
            symbol: symbol,
            value: Binding(
                get: { Double(control.value[safe: component] ?? range.lowerBound) },
                set: { newValue in
                    var value = control.value
                    guard value.indices.contains(component) else { return }
                    value[component] = Int(newValue.rounded())
                    hardware.set(control.id, value)
                }
            ),
            range: Double(range.lowerBound)...Double(range.upperBound),
            step: Double(control.reading.step(component)),
            logarithmic: control.id == "exposureTime" && range.lowerBound > 0 && range.upperBound / max(range.lowerBound, 1) > 50,
            defaultValue: control.defaultValue?[safe: component].map(Double.init),
            format: { format($0, component: component) },
            isEnabled: hardware.isEditable(control),
            help: control.spec.help,
            trailing: autoToggle
        )
    }

    private func format(_ value: Double, component: Int) -> String {
        let raw = Int(value.rounded())
        switch control.spec.id {
        case "panTilt": return String(format: "%.1f°", value / 3600)
        case "whiteBalanceComponent": return "\(raw)"
        case "exposureTime": return "\(UVCFormat.shutter(units100us: raw)) · \(String(format: "%.1f ms", value / 10))"
        default: return UVCFormat.describe(control.spec, [raw], reading: control.reading)
        }
    }
}

/// Built-in and Continuity cameras have no UVC interface; show what AVFoundation exposes.
private struct SystemCameraControls: View {
    @Environment(AppModel.self) private var model
    let camera: Camera

    var body: some View {
        let device = camera.device
        Form {
            Section {
                Note("\(camera.name) is a \(camera.kind.label.lowercased()), which macOS manages itself. It doesn't expose USB Video Class controls, so exposure, white balance and similar settings come from CamDeck's software adjustments instead.")
                Button { model.inspectorTab = .image } label: { Label("Open Image Adjustments", systemImage: "camera.filters") }
            }
            Section("What macOS exposes") {
                LabeledContent("Autofocus", value: device.isFocusModeSupported(.continuousAutoFocus) ? "Continuous" : (device.isFocusModeSupported(.autoFocus) ? "Single" : "Not adjustable"))
                LabeledContent("Click to focus/expose", value: device.isFocusPointOfInterestSupported || device.isExposurePointOfInterestSupported ? "Supported — click the preview" : "Not supported")
                LabeledContent("Exposure lock", value: device.isExposureModeSupported(.locked) ? "Supported" : "Not supported")
                LabeledContent("White balance lock", value: device.isWhiteBalanceModeSupported(.locked) ? "Supported" : "Not supported")
            }
            if device.isExposureModeSupported(.locked) || device.isWhiteBalanceModeSupported(.locked) {
                Section("Locks") {
                    if device.isExposureModeSupported(.locked) {
                        LockToggle(title: "Lock exposure", isLocked: device.exposureMode == .locked) { locked in
                            configure { $0.exposureMode = locked ? .locked : .continuousAutoExposure }
                        }
                    }
                    if device.isWhiteBalanceModeSupported(.locked) {
                        LockToggle(title: "Lock white balance", isLocked: device.whiteBalanceMode == .locked) { locked in
                            configure { $0.whiteBalanceMode = locked ? .locked : .continuousAutoWhiteBalance }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func configure(_ change: (AVCaptureDevice) -> Void) {
        let device = camera.device
        guard (try? device.lockForConfiguration()) != nil else { return }
        change(device)
        device.unlockForConfiguration()
    }
}

private struct LockToggle: View {
    let title: String
    @State var isLocked: Bool
    let apply: (Bool) -> Void

    var body: some View {
        Toggle(title, isOn: Binding(get: { isLocked }, set: { isLocked = $0; apply($0) }))
    }
}

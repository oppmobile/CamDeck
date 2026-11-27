import CamDeckKit
import SwiftUI

struct ZoomPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let geometry = model.engine.status.geometry
        Form {
            if let camera = model.selected {
                if let hardware = camera.hardware, let zoom = hardware.zoomControl {
                    Section {
                        HardwareZoomControl(hardware: hardware, control: zoom)
                    } header: {
                        Text("Camera zoom")
                    } footer: {
                        FormFooter("Hardware zoom happens in the camera, so Zoom, Teams, FaceTime and every other app see it too.")
                    }
                } else {
                    Section("Camera zoom") {
                        Note("\(camera.name) has no hardware zoom. Use CamDeck's digital zoom below — capturing above the output size makes it lossless.")
                    }
                }

                if let hardware = camera.hardware, let panTilt = hardware.panTiltControl {
                    Section("Pan & tilt") {
                        HStack(alignment: .center, spacing: 16) {
                            DirectionPad(move: { model.panStep(dx: $0, dy: $1) }, center: model.centerFraming)
                            VStack(alignment: .leading) {
                                HardwareControlRow(hardware: hardware, control: panTilt)
                            }
                        }
                        if let roll = hardware.control("roll") {
                            HardwareControlRow(hardware: hardware, control: roll)
                        }
                    }
                }

                Section {
                    SliderRow(title: "Zoom", symbol: "plus.magnifyingglass",
                              value: Binding(get: { model.image.zoom }, set: { model.setDigitalZoom($0) }),
                              range: 1...AppModel.maxDigitalZoom, logarithmic: true, defaultValue: 1,
                              format: { String(format: "%.2f×", $0) })
                    HStack(spacing: 6) {
                        ForEach([1.0, 1.5, 2, 3, 4], id: \.self) { preset in
                            let lossless = preset <= Double(geometry.losslessZoomLimit) + 0.001
                            Button {
                                model.setDigitalZoom(preset, animated: true)
                            } label: {
                                Text(preset == 1 ? "1×" : String(format: "%g×", preset))
                                    .frame(minWidth: 30)
                            }
                            .help(lossless ? "Lossless at the current resolution" : "Upscaled at the current resolution")
                            .tint(lossless ? .green : nil)
                        }
                        Spacer()
                        Button("Center", action: model.centerFraming)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    SliderRow(title: "Pan", symbol: "arrow.left.and.right", value: $model.image.panX, range: -1...1, defaultValue: 0,
                              format: { String(format: "%+.0f%%", $0 * 100) }, isEnabled: geometry.panTravel.width > 0.5)
                    SliderRow(title: "Tilt", symbol: "arrow.up.and.down", value: $model.image.panY, range: -1...1, defaultValue: 0,
                              format: { String(format: "%+.0f%%", $0 * 100) }, isEnabled: geometry.panTravel.height > 0.5)
                } header: {
                    Text("Digital zoom (CamDeck)")
                } footer: {
                    FormFooter("Scroll or pinch on the preview to zoom, drag to pan, double-click to toggle 2×. ⌃⌥⌘ = / − / 0 work from any app.")
                }

                Section("Quality") {
                    Picker("Output size", selection: $model.image.outputResolution) {
                        ForEach(OutputResolution.allCases) { Text($0.label).tag($0) }
                    }
                    LabeledContent("Lossless zoom up to") {
                        Text(geometry.losslessZoomLimit >= 1 ? String(format: "%.1f×", geometry.losslessZoomLimit) : "— (output is upscaled)")
                            .monospacedDigit()
                    }
                    if model.image.zoom > 1.001 {
                        Label(geometry.isLossless ? "Current zoom is lossless" : String(format: "Current zoom is upscaled %.1f×", geometry.scale),
                              systemImage: geometry.isLossless ? "checkmark.seal" : "exclamationmark.triangle")
                            .foregroundStyle(geometry.isLossless ? .green : .orange)
                    }
                    if let suggestion = model.losslessCaptureSuggestion, let current = model.selectedFormatSpec,
                       suggestion.height > current.height {
                        Button {
                            model.selectFormat(suggestion, frameRate: suggestion.maxFrameRate)
                            if model.image.outputResolution == .capture { model.image.outputResolution = .p1080 }
                        } label: {
                            Label("Capture at \(suggestion.resolutionLabel) for sharper zoom", systemImage: "sparkles")
                        }
                        Note("Capturing at a higher resolution than you output lets CamDeck crop instead of upscale.")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Slider, step buttons and presets for a UVC zoom control.
struct HardwareZoomControl: View {
    @Environment(AppModel.self) private var model
    let hardware: HardwareModel
    let control: ControlState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(control.spec.name, systemImage: "plus.magnifyingglass")
                Spacer()
                Text(control.text).monospacedDigit().font(.title3.weight(.semibold))
            }
            HStack(spacing: 8) {
                Button { model.zoomStep(-1) } label: { Image(systemName: "minus") }
                    .buttonRepeatBehavior(.enabled)
                Slider(value: Binding(get: { control.fraction }, set: { model.setZoomPosition($0) }), in: 0...1)
                Button { model.zoomStep(1) } label: { Image(systemName: "plus") }
                    .buttonRepeatBehavior(.enabled)
            }
            if let range = control.range {
                HStack(spacing: 6) {
                    ForEach(presets(range), id: \.label) { preset in
                        Button(preset.label) {
                            model.setZoomPosition(Double(preset.value - range.lowerBound) / Double(range.upperBound - range.lowerBound), animated: true)
                        }
                    }
                    Spacer()
                    Button("Reset") { model.resetZoom() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if let error = control.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func presets(_ range: ClosedRange<Int>) -> [(label: String, value: Int)] {
        if range.lowerBound > 0 {
            let maximum = Double(range.upperBound) / Double(range.lowerBound)
            return [1, 1.5, 2, 3, 4, 5].filter { $0 <= maximum + 0.01 }.map { factor in
                (String(format: "%g×", factor), Int((Double(range.lowerBound) * factor).rounded()))
            }
        }
        return [0, 25, 50, 75, 100].map { percent in
            ("\(percent)%", range.lowerBound + (range.upperBound - range.lowerBound) * percent / 100)
        }
    }
}

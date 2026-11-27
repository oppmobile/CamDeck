import CamDeckKit
import SwiftUI

struct ImagePanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                HStack {
                    Menu {
                        ForEach(ImagePreset.all) { preset in
                            Button { model.applyPreset(preset) } label: { Label(preset.name, systemImage: preset.symbol) }
                        }
                    } label: {
                        Label("Presets", systemImage: "swatchpalette")
                    }
                    .fixedSize()
                    Spacer()
                    Button(action: model.autoEnhance) { Label("Auto Enhance", systemImage: "wand.and.stars") }
                        .fixedSize()
                        .help("Balance exposure and white balance from the current frame (⇧⌘E)")
                }
                HStack {
                    Toggle(isOn: $model.compareOriginal) { Label("Compare Original", systemImage: "rectangle.split.2x1") }
                        .toggleStyle(.button)
                        .fixedSize()
                        .help("Set your adjustments aside and show the unprocessed image (⌘K)")
                    Spacer()
                    Button("Reset All") { model.image = model.image.withNeutralAdjustments }
                        .fixedSize()
                        .disabled(!model.image.hasAdjustments)
                }
            } footer: {
                FormFooter("Software adjustments run on the GPU inside CamDeck and apply to its preview, snapshots and recordings.")
            }

            Section {
                Toggle(isOn: $model.image.hdr) { Label("Smart HDR", systemImage: "camera.filters") }
                SliderRow(title: "Strength", value: $model.image.hdrStrength, range: 0...1, defaultValue: 0.6,
                          format: percent, isEnabled: model.image.hdr)
            } header: {
                Text("High dynamic range")
            } footer: {
                FormFooter("Tone-maps each frame: recovers bright areas, lifts shadows and restores local contrast. For the camera's own HDR/WDR, use Camera → Backlight compensation when your camera has it.")
            }

            Section("Light") {
                SliderRow(title: "Exposure", symbol: "plusminus", value: $model.image.exposure, range: -2...2, defaultValue: 0,
                          format: { String(format: "%+.2f EV", $0) })
                SliderRow(title: "Highlights", symbol: "sun.max", value: $model.image.highlights, range: 0...1, defaultValue: 0,
                          format: percent, help: "Recover detail in bright areas")
                SliderRow(title: "Shadows", symbol: "moon", value: $model.image.shadows, range: 0...1, defaultValue: 0,
                          format: percent, help: "Lift dark areas")
                SliderRow(title: "Contrast", symbol: "circle.righthalf.filled", value: $model.image.contrast, range: 0.5...1.5, defaultValue: 1,
                          format: signedPercent(around: 1))
                SliderRow(title: "Brightness", symbol: "sun.min", value: $model.image.brightness, range: -0.3...0.3, defaultValue: 0,
                          format: { String(format: "%+.0f", $0 * 100) })
                SliderRow(title: "Gamma", symbol: "chart.line.uptrend.xyaxis", value: $model.image.gamma, range: 0.5...2, defaultValue: 1,
                          format: { String(format: "%.2f", $0) }, help: "Above 1 brightens midtones")
            }

            Section("Color") {
                SliderRow(title: "Temperature", symbol: "thermometer.medium", value: $model.image.temperature, range: -100...100, defaultValue: 0,
                          format: { $0 == 0 ? "0" : String(format: "%+.0f %@", $0, $0 > 0 ? "warm" : "cool") })
                SliderRow(title: "Tint", symbol: "drop", value: $model.image.tint, range: -100...100, defaultValue: 0,
                          format: { $0 == 0 ? "0" : String(format: "%+.0f %@", $0, $0 > 0 ? "magenta" : "green") })
                SliderRow(title: "Saturation", symbol: "drop.halffull", value: $model.image.saturation, range: 0...2, defaultValue: 1,
                          format: signedPercent(around: 1))
                SliderRow(title: "Vibrance", symbol: "sparkles", value: $model.image.vibrance, range: -1...1, defaultValue: 0,
                          format: { String(format: "%+.0f%%", $0 * 100) }, help: "Boosts muted colors while protecting skin tones")
                SliderRow(title: "Hue", symbol: "paintpalette", value: $model.image.hue, range: -180...180, defaultValue: 0,
                          format: { String(format: "%+.0f°", $0) })
            }

            Section("Detail") {
                SliderRow(title: "Sharpness", symbol: "triangle", value: $model.image.sharpness, range: 0...2, defaultValue: 0,
                          format: { String(format: "%.2f", $0) })
                SliderRow(title: "Noise reduction", symbol: "aqi.medium", value: $model.image.noiseReduction, range: 0...1, defaultValue: 0,
                          format: percent, help: "Smooths sensor grain, useful in low light")
            }

            Section("Style") {
                Picker(selection: $model.image.look) {
                    ForEach(Look.allCases) { Text($0.label).tag($0) }
                } label: {
                    Label("Look", systemImage: "camera.filters")
                }
                SliderRow(title: "Vignette", symbol: "circle.dashed", value: $model.image.vignette, range: 0...1, defaultValue: 0,
                          format: percent)
            }
        }
        .formStyle(.grouped)
    }

    private func percent(_ value: Double) -> String { String(format: "%.0f%%", value * 100) }

    private func signedPercent(around center: Double) -> (Double) -> String {
        { String(format: "%+.0f%%", ($0 - center) * 100) }
    }
}

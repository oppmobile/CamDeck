import AVFoundation
import CamDeckKit
import SwiftUI

struct FormatPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let status = model.engine.status
        if let camera = model.selected {
            let spec = model.selectedFormatSpec
            let sameSize = camera.formats.filter { $0.width == spec?.width && $0.height == spec?.height }
            let current = camera.bestFormat(matching: spec ?? FormatSpec(width: 0, height: 0, frameRate: 0, pixelFormat: nil))?.format
            Form {
                Section {
                    ForEach(camera.resolutions) { resolution in
                        ResolutionRow(format: resolution, isSelected: resolution.width == spec?.width && resolution.height == spec?.height,
                                      maxRate: camera.formats.filter { $0.resolutionKey == resolution.resolutionKey }.map(\.maxFrameRate).max() ?? 0) {
                            choose(resolution, in: camera, keeping: spec)
                        }
                    }
                } header: {
                    Text("Capture resolution")
                } footer: {
                    FormFooter("Higher resolutions give digital zoom more pixels to work with. Video apps choose their own resolution when they open the camera.")
                }

                if let current {
                    Section("Frame rate & encoding") {
                        Picker("Frame rate", selection: Binding(get: { spec?.frameRate ?? current.maxFrameRate },
                                                                set: { model.selectFormat(current, frameRate: $0) })) {
                            ForEach(current.frameRates, id: \.self) { rate in
                                Text(String(format: rate.rounded() == rate ? "%.0f fps" : "%.2f fps", rate)).tag(rate)
                            }
                        }
                        if sameSize.count > 1 {
                            Picker("Pixel format", selection: Binding(get: { current.id }, set: { id in
                                if let format = sameSize.first(where: { $0.id == id }) {
                                    let rate = spec.map { format.frameRange(containing: $0.frameRate) != nil ? $0.frameRate : format.maxFrameRate } ?? format.maxFrameRate
                                    model.selectFormat(format, frameRate: rate)
                                }
                            })) {
                                ForEach(sameSize) { format in
                                    Text("\(format.pixelFormatName) · up to \(Int(format.maxFrameRate)) fps").tag(format.id)
                                }
                            }
                        }
                        let colorSpaces = current.format.supportedColorSpaces
                        if colorSpaces.count > 1 {
                            Picker("Color space", selection: Binding(get: { camera.device.activeColorSpace }, set: { model.setColorSpace($0) })) {
                                ForEach(colorSpaces, id: \.rawValue) { space in
                                    Text(space == .P3_D65 ? "Display P3 (wide color)" : "sRGB").tag(space)
                                }
                            }
                        }
                        if !current.supportedEffects.isEmpty {
                            LabeledContent("Video effects", value: current.supportedEffects.joined(separator: ", "))
                        }
                    }
                }

                Section("Framing & orientation") {
                    Picker("Aspect ratio", selection: $model.image.aspect) {
                        ForEach(OutputAspect.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Rotation", selection: $model.image.rotation) {
                        Text("0°").tag(0)
                        Text("90°").tag(90)
                        Text("180°").tag(180)
                        Text("270°").tag(270)
                    }
                    .pickerStyle(.segmented)
                    Toggle("Mirror horizontally", isOn: $model.image.mirror)
                    Toggle("Flip vertically", isOn: $model.image.flip)
                }

                Section("Live stream") {
                    LabeledContent("Camera delivers") {
                        Text(status.isRunning ? "\(Int(status.bufferSize.width)) × \(Int(status.bufferSize.height))" : "—").monospacedDigit()
                    }
                    LabeledContent("CamDeck outputs") {
                        Text(status.isRunning ? "\(Int(status.geometry.outputSize.width)) × \(Int(status.geometry.outputSize.height))" : "—").monospacedDigit()
                    }
                    LabeledContent("Measured frame rate") {
                        Text(status.isRunning ? String(format: "%.1f fps", status.measuredFPS) : "—").monospacedDigit()
                    }
                    LabeledContent("Dropped frames", value: "\(status.droppedFrames)")
                    if status.isRunning, let spec, Int(status.bufferSize.width) != spec.width, status.bufferSize.width > 0 {
                        Note("Another app is using the camera at a different resolution, so macOS is delivering \(Int(status.bufferSize.width))×\(Int(status.bufferSize.height)).",
                             symbol: "exclamationmark.triangle")
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    private func choose(_ resolution: CameraFormat, in camera: Camera, keeping spec: FormatSpec?) {
        let candidates = camera.formats.filter { $0.resolutionKey == resolution.resolutionKey }
        let format = candidates.first { candidate in
            guard let spec, candidate.pixelFormat == spec.pixelFormat else { return false }
            return candidate.frameRange(containing: spec.frameRate) != nil
        } ?? candidates.max { $0.maxFrameRate < $1.maxFrameRate }
            ?? resolution
        let rate = spec.flatMap { format.frameRange(containing: $0.frameRate) != nil ? $0.frameRate : nil } ?? format.maxFrameRate
        model.selectFormat(format, frameRate: rate)
    }
}

private struct ResolutionRow: View {
    let format: CameraFormat
    let isSelected: Bool
    let maxRate: Double
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(format.resolutionLabel).monospacedDigit().fontWeight(isSelected ? .semibold : .regular)
                        if let nickname = format.nickname {
                            Text(nickname).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("\(format.aspectLabel) · \(String(format: "%.1f", format.megapixels)) MP · up to \(Int(maxRate)) fps")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

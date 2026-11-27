import AVFoundation
import CamDeckKit
import SwiftUI

struct PreviewArea: View {
    @Environment(AppModel.self) private var model
    @State private var flash = false

    var body: some View {
        let status = model.engine.status
        GeometryReader { proxy in
            let rect = videoRect(for: status.geometry.outputSize, in: proxy.size, fill: model.view.fill)
            ZStack {
                PreviewSurface(engine: model.engine, fill: model.view.fill, interactions: model.previewInteractions)

                if status.isRunning {
                    GuidesOverlay(options: model.view, rect: rect).allowsHitTesting(false)
                } else {
                    PreviewPlaceholder()
                }

                if flash {
                    Color.white.opacity(0.6).allowsHitTesting(false)
                }

                VStack(spacing: 0) {
                    HStack(alignment: .top) {
                        if model.view.stats, status.isRunning { StreamInfoBadge() }
                        Spacer()
                        StatusBadges()
                    }
                    Spacer()
                    HStack(alignment: .bottom) {
                        if status.isRunning { ZoomCapsule() }
                        Spacer()
                        if model.view.histogram, status.isRunning, !status.histogram.luma.isEmpty {
                            HistogramView(histogram: status.histogram).allowsHitTesting(false)
                        }
                    }
                }
                .padding(12)

                if let toast = model.toast {
                    VStack {
                        Spacer()
                        ToastView(toast: toast)
                            .padding(.bottom, 64)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
            .animation(.easeOut(duration: 0.2), value: model.toast)
            .onChange(of: rect, initial: true) { _, newRect in model.previewVideoRect = newRect }
        }
        .background(Color.black)
        .onChange(of: model.flashToken) { _, _ in
            flash = true
            withAnimation(.easeOut(duration: 0.35)) { flash = false }
        }
    }
}

private struct PreviewPlaceholder: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let status = model.engine.status
        Group {
            if model.cameras.isEmpty {
                ContentUnavailableView("No Camera Connected", systemImage: "web.camera",
                                       description: Text("Plug in a webcam and it appears here automatically."))
            } else if model.authorization == .denied || model.authorization == .restricted {
                ContentUnavailableView {
                    Label("Camera Access Is Off", systemImage: "video.slash")
                } description: {
                    Text("CamDeck needs camera access to show a preview. Hardware controls in the inspector keep working without it.")
                } actions: {
                    Button("Open Privacy Settings", action: model.openPrivacySettings)
                }
            } else if model.authorization == .notDetermined {
                ContentUnavailableView {
                    Label("Allow Camera Access", systemImage: "video")
                } description: {
                    Text("CamDeck shows a live preview so you can see what your settings do.")
                } actions: {
                    Button("Continue", action: model.requestCameraAccess)
                }
            } else if !model.previewEnabled {
                ContentUnavailableView {
                    Label("Preview Off", systemImage: "video.slash")
                } description: {
                    Text("The camera is released. Hardware settings can still be changed.")
                } actions: {
                    Button("Start Preview", action: model.togglePreview)
                }
            } else if let error = status.error {
                ContentUnavailableView {
                    Label("Camera Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { model.updateCapture(restart: true) }
                }
            } else {
                ProgressView("Starting \(model.selected?.name ?? "camera")…")
                    .controlSize(.large)
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}

private struct StreamInfoBadge: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let status = model.engine.status
        let geometry = status.geometry
        let capture = status.bufferSize
        VStack(alignment: .leading, spacing: 2) {
            Text("Capture \(Int(capture.width))×\(Int(capture.height)) → Output \(Int(geometry.outputSize.width))×\(Int(geometry.outputSize.height))")
            HStack(spacing: 8) {
                Text(String(format: "%.1f fps", status.measuredFPS))
                if status.droppedFrames > 0 { Text("\(status.droppedFrames) dropped").foregroundStyle(.orange) }
                if model.image.zoom > 1.001 {
                    Text(String(format: "%.1f× digital", model.image.zoom))
                    Text(geometry.isLossless ? "lossless" : String(format: "upscaled %.1f×", geometry.scale))
                        .foregroundStyle(geometry.isLossless ? .green : .orange)
                }
                if model.compareOriginal { Text("original").foregroundStyle(.yellow) }
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .allowsHitTesting(false)
    }
}

private struct StatusBadges: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let status = model.engine.status
        HStack(spacing: 6) {
            if let camera = model.selected, camera.isInUseByOtherApp {
                StatusPill(text: "In use by another app", symbol: "dot.radiowaves.left.and.right", tint: .orange)
            }
            if status.isRecording, let started = status.recordingStarted {
                TimelineView(.periodic(from: started, by: 1)) { context in
                    let seconds = Int(context.date.timeIntervalSince(started))
                    StatusPill(text: String(format: "REC %02d:%02d%@", seconds / 60, seconds % 60, status.recordingHasAudio ? "" : " · no audio"),
                               symbol: "record.circle.fill", tint: .red)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Bottom-left zoom control that drives hardware zoom when the camera has it, digital zoom otherwise.
private struct ZoomCapsule: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Button { model.zoomStep(-1) } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(.plain)
                .help("Zoom out (⌘−)")
            Slider(value: Binding(get: { model.zoomPosition }, set: { model.setZoomPosition($0) }), in: 0...1)
                .frame(width: 150)
                .controlSize(.small)
            Button { model.zoomStep(1) } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(.plain)
                .help("Zoom in (⌘=)")
            Text(model.zoomLabel)
                .font(.caption.monospacedDigit().weight(.semibold))
                .frame(minWidth: 38, alignment: .leading)
            Text(model.hasHardwareZoom ? "camera" : "digital")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.black.opacity(0.55), in: Capsule())
        .help("Scroll or pinch on the preview to zoom, drag to pan, double-click to toggle 2×")
    }
}

private struct ToastView: View {
    let toast: Toast

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: toast.symbol)
            Text(toast.text).lineLimit(2)
            if let url = toast.url {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .shadow(radius: 8, y: 2)
    }
}

/// Composition guides drawn over the video rectangle.
struct GuidesOverlay: View {
    let options: ViewOptions
    let rect: CGRect

    var body: some View {
        Canvas { context, _ in
            let line = Color.white.opacity(0.55)
            if options.grid {
                var path = Path()
                for i in 1...2 {
                    let x = rect.minX + rect.width * CGFloat(i) / 3
                    let y = rect.minY + rect.height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: rect.minY)); path.addLine(to: CGPoint(x: x, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
                context.stroke(path, with: .color(line), lineWidth: 0.75)
            }
            if options.centerMark {
                let size = min(rect.width, rect.height) * 0.04
                var path = Path()
                path.move(to: CGPoint(x: rect.midX - size, y: rect.midY)); path.addLine(to: CGPoint(x: rect.midX + size, y: rect.midY))
                path.move(to: CGPoint(x: rect.midX, y: rect.midY - size)); path.addLine(to: CGPoint(x: rect.midX, y: rect.midY + size))
                context.stroke(path, with: .color(.white.opacity(0.8)), lineWidth: 1)
            }
            if options.safeAreas {
                for (inset, label) in [(0.05, "Action safe"), (0.1, "Title safe")] {
                    let safe = rect.insetBy(dx: rect.width * inset, dy: rect.height * inset)
                    context.stroke(Path(safe), with: .color(.yellow.opacity(0.6)), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
                    context.draw(Text(label).font(.caption2).foregroundStyle(.yellow.opacity(0.8)),
                                 at: CGPoint(x: safe.minX + 4, y: safe.minY + 4), anchor: .topLeading)
                }
            }
            if let raw = options.aspectGuide, let ratio = OutputAspect(rawValue: raw)?.ratio {
                var guide = rect
                if rect.width / rect.height > ratio {
                    guide.size.width = rect.height * ratio
                    guide.origin.x = rect.midX - guide.width / 2
                } else {
                    guide.size.height = rect.width / ratio
                    guide.origin.y = rect.midY - guide.height / 2
                }
                var shade = Path(rect)
                shade.addRect(guide)
                context.fill(shade, with: .color(.black.opacity(0.45)), style: FillStyle(eoFill: true))
                context.stroke(Path(guide), with: .color(.white.opacity(0.8)), lineWidth: 1)
                context.draw(Text(raw).font(.caption.weight(.semibold)).foregroundStyle(.white),
                             at: CGPoint(x: guide.maxX - 6, y: guide.minY + 6), anchor: .topTrailing)
            }
        }
    }
}

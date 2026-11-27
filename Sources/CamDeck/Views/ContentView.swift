import CamDeckKit
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var showInspector = true

    var body: some View {
        NavigationSplitView {
            CameraSidebar()
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
        } detail: {
            PreviewArea()
                .inspector(isPresented: $showInspector) {
                    InspectorView()
                        .inspectorColumnWidth(min: 340, ideal: 380, max: 520)
                }
                .toolbar { toolbar }
        }
        .navigationTitle(model.selected?.name ?? "CamDeck")
        .navigationSubtitle(model.selected?.subtitle ?? "")
        .onAppear { model.mainWindowVisible = true }
        .onDisappear { model.mainWindowVisible = false }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        let status = model.engine.status
        ToolbarItemGroup(placement: .primaryAction) {
            Button(action: model.togglePreview) {
                Label(model.previewEnabled ? "Stop Preview" : "Start Preview",
                      systemImage: model.previewEnabled ? "video.slash" : "video")
            }
            .help(model.previewEnabled ? "Stop the preview and release the camera (⇧⌘P)" : "Start the preview (⇧⌘P)")

            Button(action: model.takeSnapshot) { Label("Snapshot", systemImage: "camera") }
                .help("Save a still of the processed image (⇧⌘S)")
                .disabled(!status.isRunning)

            Button(action: model.toggleRecording) {
                Label(status.isRecording ? "Stop Recording" : "Record",
                      systemImage: status.isRecording ? "stop.circle.fill" : "record.circle")
            }
            .help(status.isRecording ? "Stop recording (⇧⌘R)" : "Record the processed video (⇧⌘R)")
            .tint(status.isRecording ? .red : nil)
            .disabled(!status.isRunning && !status.isRecording)

            OverlayMenu()

            Toggle(isOn: Binding(get: { model.compareOriginal }, set: { model.compareOriginal = $0 })) {
                Label("Compare", systemImage: "rectangle.split.2x1")
            }
            .help("Show the image without CamDeck's adjustments (⌘K)")

            Button { showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
                .help("Show or hide the controls")
        }
    }
}

struct OverlayMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Menu {
            Section("Preview") {
                Toggle("Fill Window", isOn: $model.view.fill)
                Toggle("Histogram", isOn: $model.view.histogram)
                Toggle("Stream Info", isOn: $model.view.stats)
            }
            Section("Guides") {
                Toggle("Rule-of-Thirds Grid", isOn: $model.view.grid)
                Toggle("Center Mark", isOn: $model.view.centerMark)
                Toggle("Safe Areas", isOn: $model.view.safeAreas)
                Picker("Aspect Guide", selection: $model.view.aspectGuide) {
                    Text("None").tag(String?.none)
                    ForEach(OutputAspect.allCases.filter { $0 != .native }) { aspect in
                        Text(aspect.label).tag(Optional(aspect.rawValue))
                    }
                }
            }
            Section("Exposure & Focus Aids") {
                Toggle("Zebra Stripes (Overexposure)", isOn: $model.overlays.zebra)
                Toggle("Focus Peaking", isOn: $model.overlays.focusPeaking)
            }
        } label: {
            Label("Overlays", systemImage: "square.grid.3x3")
        }
        .help("Guides, histogram, zebra stripes and focus peaking")
    }
}

struct CameraSidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selectedID) {
            Section("Cameras") {
                ForEach(model.cameras) { camera in
                    CameraRow(camera: camera, isLive: camera.id == model.selectedID && model.engine.status.isRunning)
                        .tag(camera.id)
                }
            }
        }
        .overlay {
            if model.cameras.isEmpty {
                ContentUnavailableView("No Cameras", systemImage: "web.camera",
                                       description: Text("Connect a webcam, or unlock your iPhone nearby for Continuity Camera."))
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button(action: model.refreshCameras) { Label("Rescan", systemImage: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Look for newly connected cameras")
                Spacer()
            }
            .padding(10)
        }
    }
}

struct CameraRow: View {
    let camera: Camera
    let isLive: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: camera.kind.symbol)
                .font(.title3)
                .frame(width: 26)
                .foregroundStyle(isLive ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(camera.name).lineLimit(1)
                Text(camera.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if camera.isInUseByOtherApp {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .foregroundStyle(.orange)
                    .help("In use by another app")
            }
            if camera.isSuspended {
                Image(systemName: "eye.slash").foregroundStyle(.secondary).help("Camera is suspended (shutter or lid closed)")
            }
        }
        .padding(.vertical, 3)
    }
}

struct InspectorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            Picker("Section", selection: $model.inspectorTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Image(systemName: tab.symbol)
                        .help(tab.title)
                        .accessibilityLabel(tab.title)
                        .tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.top, 10)

            Text(model.inspectorTab.title)
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 2)

            Group {
                if model.selected == nil {
                    ContentUnavailableView("No Camera Selected", systemImage: "web.camera")
                } else {
                    switch model.inspectorTab {
                    case .zoom: ZoomPanel()
                    case .format: FormatPanel()
                    case .virtualCamera: VirtualCameraPanel()
                    case .camera: HardwarePanel()
                    case .image: ImagePanel()
                    case .effects: EffectsPanel()
                    case .profiles: ProfilesPanel()
                    case .info: InfoPanel()
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }
}

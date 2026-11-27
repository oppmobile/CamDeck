import AVFoundation
import AppKit
import CamDeckKit
import Carbon.HIToolbox
import Observation
import UniformTypeIdentifiers

enum InspectorTab: String, CaseIterable, Identifiable {
    case zoom, format, virtualCamera, camera, image, effects, profiles, info

    var id: String { rawValue }

    var title: String {
        switch self {
        case .zoom: "Zoom & Framing"
        case .format: "Resolution & Format"
        case .virtualCamera: "Virtual Camera"
        case .camera: "Camera Hardware"
        case .image: "Image Adjustments"
        case .effects: "Video Effects"
        case .profiles: "Profiles & Automation"
        case .info: "Device Info"
        }
    }

    var symbol: String {
        switch self {
        case .zoom: "plus.magnifyingglass"
        case .format: "aspectratio"
        case .virtualCamera: "camera.on.rectangle"
        case .camera: "camera.aperture"
        case .image: "camera.filters"
        case .effects: "sparkles"
        case .profiles: "person.crop.rectangle.stack"
        case .info: "info.circle"
        }
    }
}

struct Toast: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let symbol: String
    let url: URL?
}

/// The app's single source of truth: cameras, selection, capture, settings, profiles and automation.
@Observable
final class AppModel {
    static let shared = AppModel()
    static let maxDigitalZoom = 10.0

    private(set) var cameras: [Camera] = []
    var selectedID: String? {
        didSet { if oldValue != selectedID { selectionChanged() } }
    }
    var selected: Camera? { cameras.first { $0.id == selectedID } }

    private(set) var authorization = AVCaptureDevice.authorizationStatus(for: .video)
    let engine = CaptureEngine()
    let virtualCamera: VirtualCameraManager

    init() {
        virtualCamera = VirtualCameraManager(context: engine.context)
        engine.virtualFeed = virtualCamera.feed
    }

    /// The user's intent from the toolbar; capture also needs a visible preview.
    var previewEnabled = true { didSet { updateCapture() } }
    var mainWindowVisible = false { didSet { if oldValue != mainWindowVisible { updateCapture() } } }
    var mirrorVisible = false { didSet { if oldValue != mirrorVisible { updateCapture() } } }

    var image = ImageSettings() {
        didSet {
            guard image != oldValue else { return }
            engine.processor.settings = image
            if !isLoadingImage { scheduleImageSave() }
        }
    }
    var compareOriginal = false { didSet { engine.processor.bypassAdjustments = compareOriginal } }
    var overlays = OverlayOptions() { didSet { engine.overlayOptions = overlays } }
    var view = ViewOptions.load() {
        didSet {
            view.save()
            engine.histogramEnabled = view.histogram
        }
    }
    var inspectorTab: InspectorTab = .zoom
    var toast: Toast?
    var flashToken = 0

    private(set) var library = ProfileLibrary.load()

    @ObservationIgnored private var started = false
    @ObservationIgnored private var isLoadingImage = false
    @ObservationIgnored private let discovery = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
        mediaType: .video, position: .unspecified)
    @ObservationIgnored private var discoveryObservation: NSKeyValueObservation?
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var timers: [Timer] = []
    @ObservationIgnored private var libraryWork: DispatchWorkItem?
    @ObservationIgnored private var imageWork: DispatchWorkItem?
    @ObservationIgnored private var hardwareWork: [String: DispatchWorkItem] = [:]
    @ObservationIgnored private var retries: [String: Int] = [:]
    @ObservationIgnored private var zoomAnimation: Task<Void, Never>?
    @ObservationIgnored private var gestureStart: (zoom: Double, position: Double, pan: CGPoint, panTilt: [Int])?

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        engine.processor.settings = image
        engine.histogramEnabled = view.histogram

        discoveryObservation = discovery.observe(\.devices, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshCameras() }
        }
        let center = NotificationCenter.default
        for name in [NSNotification.Name.AVCaptureDeviceWasConnected, .AVCaptureDeviceWasDisconnected] {
            notificationTokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshCameras()
            })
        }
        notificationTokens.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.selected?.hardware?.refresh()
        })

        // Live readback of values the camera adjusts on its own (auto exposure, auto white balance…).
        timers.append(Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, self.mainWindowVisible, [.camera, .zoom].contains(self.inspectorTab) else { return }
            self.selected?.hardware?.pollAutomaticValues()
        })
        // Optional enforcement while another app uses the camera.
        timers.append(Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, Preferences.enforceWhileInUse else { return }
            for camera in self.cameras where camera.isInUseByOtherApp {
                if let desired = self.desiredHardware(for: camera) { camera.hardware?.apply(desired) }
            }
        })

        #if DEBUG
        if DebugSnapshots.isActive {
            previewEnabled = false
            refreshCameras()
            DebugSnapshots.run()
            return
        }
        #endif
        requestCameraAccess()
        refreshCameras()
        updateHotkeys()

        // When a video app opens CamDeck Camera, capture starts even with the window closed.
        virtualCamera.onConsumerChange = { [weak self] _ in self?.updateCapture() }
        virtualCamera.start()
        // `open -a CamDeck --args --install-virtual-camera` installs it without clicking through the UI.
        if CommandLine.arguments.contains("--install-virtual-camera") {
            inspectorTab = .virtualCamera
            virtualCamera.install()
        }
    }

    func shutdown() {
        virtualCamera.stop()
        engine.stop()
        try? library.save()
    }

    func requestCameraAccess() {
        authorization = AVCaptureDevice.authorizationStatus(for: .video)
        guard authorization == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .video) { _ in
            DispatchQueue.main.async {
                self.authorization = AVCaptureDevice.authorizationStatus(for: .video)
                self.refreshCameras()
                self.updateCapture()
            }
        }
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
    }

    // MARK: Cameras

    func refreshCameras() {
        // Never list CamDeck's own virtual camera: capturing from it would feed it back into itself.
        let devices = discovery.devices.filter { !VirtualCameraID.matches($0) }
        let uvcDevices = UVCDevice.all()
        let previouslySelected = selected
        var next: [Camera] = []
        var fresh: [Camera] = []

        for device in devices {
            if let existing = cameras.first(where: { $0.id == device.uniqueID && $0.device === device }) {
                if existing.hardware == nil, existing.kind == .usb, let match = CameraMatcher.match(
                    uniqueID: device.uniqueID, modelID: device.modelID, name: device.localizedName, among: uvcDevices) {
                    existing.attach(match)
                    fresh.append(existing)
                }
                next.append(existing)
            } else {
                let camera = Camera(device: device)
                if let match = CameraMatcher.match(uniqueID: device.uniqueID, modelID: device.modelID,
                                                   name: device.localizedName, among: uvcDevices) {
                    camera.attach(match)
                }
                camera.onUsageChange = { [weak self] camera in self?.usageChanged(camera) }
                next.append(camera)
                fresh.append(camera)
            }
        }

        cameras = next.sorted(by: Camera.order)
        for camera in fresh { prepare(camera) }

        if selected == nil {
            let remembered = Preferences.lastCameraID.flatMap { id in cameras.first { $0.id == id } }
            selectedID = (remembered ?? cameras.first)?.id
        } else if let current = selected, current !== previouslySelected {
            // Same camera replugged: macOS hands out a new device object, so restart on it.
            selectionChanged()
        }

        // A USB camera's control interface can show up a moment after the camera itself.
        for camera in cameras where camera.kind == .usb && camera.hardware == nil {
            let attempts = retries[camera.id, default: 0]
            guard attempts < 3 else { continue }
            retries[camera.id] = attempts + 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refreshCameras() }
        }
    }

    private func prepare(_ camera: Camera) {
        guard let hardware = camera.hardware else { return }
        hardware.onUserChange = { [weak self, weak camera] in
            guard let self, let camera else { return }
            self.scheduleHardwareSave(camera)
        }
        hardware.load { [weak self] in self?.applyConnectPolicy(camera) }
        if camera.id == selectedID {
            isLoadingImage = true
            image = library.lastImage[camera.key] ?? image
            isLoadingImage = false
        }
    }

    private func selectionChanged() {
        zoomAnimation?.cancel()
        guard let camera = selected else {
            updateCapture()
            return
        }
        Preferences.lastCameraID = camera.id
        isLoadingImage = true
        image = library.lastImage[camera.key] ?? ImageSettings()
        isLoadingImage = false
        updateCapture()
        camera.hardware?.refresh()
    }

    // MARK: Capture

    func updateCapture(restart: Bool = false) {
        let previewing = previewEnabled && (mainWindowVisible || mirrorVisible)
        guard started, let camera = selected, authorization == .authorized, previewing || virtualCamera.isConsumerActive else {
            engine.stop()
            return
        }
        let choice = captureFormat(for: camera)
        engine.start(device: camera.device, format: choice.format?.format, frameRate: choice.frameRate, restart: restart)
    }

    func togglePreview() { previewEnabled.toggle() }

    private func captureFormat(for camera: Camera) -> (format: CameraFormat?, frameRate: Double?) {
        if let spec = library.lastFormat[camera.key], let match = camera.bestFormat(matching: spec) {
            return (match.format, match.frameRate)
        }
        let fallback = camera.initialFormat ?? camera.activeFormat
        return (fallback, fallback?.maxFrameRate)
    }

    var selectedFormatSpec: FormatSpec? {
        guard let camera = selected else { return nil }
        if let spec = library.lastFormat[camera.key], camera.bestFormat(matching: spec) != nil { return spec }
        let choice = captureFormat(for: camera)
        return choice.format.map { FormatSpec(width: $0.width, height: $0.height, frameRate: choice.frameRate ?? $0.maxFrameRate, pixelFormat: $0.pixelFormat) }
    }

    func selectFormat(_ format: CameraFormat, frameRate: Double) {
        guard let camera = selected else { return }
        let rate = format.frameRange(containing: frameRate) != nil ? frameRate : format.maxFrameRate
        library.lastFormat[camera.key] = FormatSpec(width: format.width, height: format.height, frameRate: rate, pixelFormat: format.pixelFormat)
        saveLibrary()
        updateCapture(restart: true)
    }

    func setColorSpace(_ colorSpace: AVCaptureColorSpace) {
        guard let device = selected?.device, (try? device.lockForConfiguration()) != nil else { return }
        device.activeColorSpace = colorSpace
        device.unlockForConfiguration()
    }

    /// The capture size the lossless-zoom hint should recommend, if the camera has one.
    var losslessCaptureSuggestion: CameraFormat? {
        guard let camera = selected else { return nil }
        let output = engine.status.geometry.outputSize
        guard output.height > 0 else { return nil }
        return camera.resolutions.first { CGFloat($0.height) >= output.height * 2 && $0.width * 9 == $0.height * 16 }
            ?? camera.resolutions.first { CGFloat($0.height) >= output.height * 1.5 }
    }

    // MARK: Zoom & pan (hardware when the camera has it, CamDeck's digital zoom otherwise)

    var hasHardwareZoom: Bool { selected?.hardware?.zoomControl != nil }

    /// 0...1 position for unified zoom sliders.
    var zoomPosition: Double {
        if let control = selected?.hardware?.zoomControl { return control.fraction }
        return log(max(image.zoom, 1)) / log(Self.maxDigitalZoom)
    }

    var zoomLabel: String {
        if let control = selected?.hardware?.zoomControl { return control.text }
        return String(format: "%.1f×", image.zoom)
    }

    func setZoomPosition(_ position: Double, animated: Bool = false) {
        let t = min(max(position, 0), 1)
        if let hardware = selected?.hardware, let control = hardware.zoomControl, let range = control.range {
            let target = Double(range.lowerBound) + t * Double(range.upperBound - range.lowerBound)
            animate(from: Double(control.value[0]), to: target, enabled: animated) { hardware.set(control.id, [Int($0.rounded())]) }
        } else {
            setDigitalZoom(pow(Self.maxDigitalZoom, t), animated: animated)
        }
    }

    func setDigitalZoom(_ zoom: Double, animated: Bool = false) {
        let target = min(max(zoom, 1), Self.maxDigitalZoom)
        animate(from: image.zoom, to: target, enabled: animated) { [weak self] in self?.image.zoom = $0 }
    }

    func zoomStep(_ direction: Int, announce: Bool = false) {
        if let hardware = selected?.hardware, let control = hardware.zoomControl, let range = control.range {
            let step = max(control.step, (range.upperBound - range.lowerBound) / 16)
            let target = min(max((control.value.first ?? range.lowerBound) + direction * step, range.lowerBound), range.upperBound)
            animate(from: Double(control.value[0]), to: Double(target), enabled: Preferences.smoothZoom) { hardware.set(control.id, [Int($0.rounded())]) }
            if announce { HUD.shared.show(symbol: "plus.magnifyingglass", title: "Zoom \(UVCFormat.describe(control.spec, [target], reading: control.reading))", detail: selected?.name) }
        } else {
            let target = min(max(image.zoom * pow(1.2, Double(direction)), 1), Self.maxDigitalZoom)
            setDigitalZoom(target, animated: Preferences.smoothZoom)
            if announce { HUD.shared.show(symbol: "plus.magnifyingglass", title: String(format: "Digital zoom %.1f×", target), detail: "Applies to CamDeck's preview and recordings") }
        }
    }

    func resetZoom(announce: Bool = false) {
        if let hardware = selected?.hardware, let control = hardware.zoomControl, let range = control.range {
            let target = control.defaultValue?.first ?? range.lowerBound
            animate(from: Double(control.value[0]), to: Double(target), enabled: Preferences.smoothZoom) { hardware.set(control.id, [Int($0.rounded())]) }
            if let panTilt = hardware.panTiltControl, let defaults = panTilt.defaultValue { hardware.set(panTilt.id, defaults) }
        }
        var reset = image
        reset.panX = 0
        reset.panY = 0
        image = reset
        setDigitalZoom(1, animated: Preferences.smoothZoom)
        if announce { HUD.shared.show(symbol: "arrow.down.right.and.arrow.up.left", title: "Zoom reset", detail: selected?.name) }
    }

    func panStep(dx: Int, dy: Int, announce: Bool = false) {
        if let hardware = selected?.hardware, let control = hardware.panTiltControl,
           let panRange = control.range(0), let tiltRange = control.range(1) {
            let panStep = max(control.reading.step(0), (panRange.upperBound - panRange.lowerBound) / 20)
            let tiltStep = max(control.reading.step(1), (tiltRange.upperBound - tiltRange.lowerBound) / 20)
            hardware.set(control.id, [control.value[0] + dx * panStep, control.value[1] + dy * tiltStep])
            if announce { HUD.shared.show(symbol: "arrow.up.and.down.and.arrow.left.and.right", title: "Pan & tilt", detail: control.text) }
        } else {
            var moved = image
            moved.panX = min(max(moved.panX + Double(dx) * 0.1, -1), 1)
            moved.panY = min(max(moved.panY + Double(dy) * 0.1, -1), 1)
            image = moved
            if announce { HUD.shared.show(symbol: "arrow.up.and.down.and.arrow.left.and.right", title: "Digital pan", detail: String(format: "%.0f%% · %.0f%%", moved.panX * 100, moved.panY * 100)) }
        }
    }

    func centerFraming() {
        var centered = image
        centered.panX = 0
        centered.panY = 0
        image = centered
        if let hardware = selected?.hardware, let panTilt = hardware.panTiltControl {
            hardware.set(panTilt.id, panTilt.defaultValue ?? [0, 0])
        }
    }

    private func animate(from: Double, to: Double, enabled: Bool, apply: @escaping (Double) -> Void) {
        zoomAnimation?.cancel()
        guard enabled, abs(to - from) > 1e-6 else {
            apply(to)
            return
        }
        zoomAnimation = Task { @MainActor in
            let steps = 10
            for step in 1...steps {
                if Task.isCancelled { return }
                let t = Double(step) / Double(steps)
                let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
                apply(from + (to - from) * eased)
                try? await Task.sleep(nanoseconds: 22_000_000)
            }
        }
    }

    // MARK: Preview gestures

    var previewInteractions: PreviewInteractions {
        PreviewInteractions(
            scroll: { [weak self] delta in self?.scrollZoom(delta) },
            magnify: { [weak self] delta, ended in self?.magnify(delta, ended: ended) },
            drag: { [weak self] translation, ended in self?.drag(translation, ended: ended) },
            click: { [weak self] point in self?.click(at: point) },
            doubleClick: { [weak self] _ in self?.toggleQuickZoom() }
        )
    }

    /// Set by the preview so gestures can convert points into frame coordinates.
    @ObservationIgnored var previewVideoRect: CGRect = .zero

    private func scrollZoom(_ delta: CGFloat) {
        zoomAnimation?.cancel()
        if hasHardwareZoom {
            setZoomPosition(zoomPosition + Double(delta) * 0.02)
        } else {
            setDigitalZoom(image.zoom * pow(1.04, Double(delta)))
        }
    }

    private func magnify(_ delta: CGFloat, ended: Bool) {
        zoomAnimation?.cancel()
        if hasHardwareZoom {
            setZoomPosition(zoomPosition + Double(delta) * 0.6)
        } else {
            setDigitalZoom(image.zoom * (1 + Double(delta)))
        }
    }

    private func drag(_ translation: CGSize, ended: Bool) {
        if ended {
            gestureStart = nil
            return
        }
        if gestureStart == nil {
            gestureStart = (image.zoom, zoomPosition, CGPoint(x: image.panX, y: image.panY), selected?.hardware?.panTiltControl?.value ?? [])
        }
        guard let start = gestureStart, previewVideoRect.width > 0 else { return }

        if let hardware = selected?.hardware, let control = hardware.panTiltControl,
           let panRange = control.range(0), let tiltRange = control.range(1), start.panTilt.count == 2 {
            // Dragging the full width of the preview moves a third of the mechanical range.
            let panDelta = -Double(translation.width / previewVideoRect.width) * Double(panRange.upperBound - panRange.lowerBound) / 3
            let tiltDelta = Double(translation.height / previewVideoRect.height) * Double(tiltRange.upperBound - tiltRange.lowerBound) / 3
            hardware.set(control.id, [start.panTilt[0] + Int(panDelta), start.panTilt[1] + Int(tiltDelta)])
            return
        }

        // Digital pan: move the crop so the image follows the pointer.
        let geometry = engine.status.geometry
        guard geometry.cropRect.width > 0 else { return }
        var moved = image
        if geometry.panTravel.width > 0.5 {
            let sourcePoints = translation.width * geometry.cropRect.width / previewVideoRect.width
            moved.panX = min(max(Double(start.pan.x) - Double(sourcePoints / geometry.panTravel.width), -1), 1)
        }
        if geometry.panTravel.height > 0.5 {
            let sourcePoints = translation.height * geometry.cropRect.height / previewVideoRect.height
            moved.panY = min(max(Double(start.pan.y) + Double(sourcePoints / geometry.panTravel.height), -1), 1)
        }
        image = moved
    }

    private func toggleQuickZoom() {
        if zoomPosition > 0.02 {
            resetZoom()
        } else if let control = selected?.hardware?.zoomControl, let range = control.range {
            let doubled = (range.lowerBound > 0 ? range.lowerBound * 2 : (range.lowerBound + range.upperBound) / 2)
            let target = Double(min(doubled, range.upperBound) - range.lowerBound) / Double(range.upperBound - range.lowerBound)
            setZoomPosition(target, animated: Preferences.smoothZoom)
        } else {
            setDigitalZoom(2, animated: Preferences.smoothZoom)
        }
    }

    /// Click to focus and expose, on cameras that support a point of interest.
    private func click(at point: CGPoint) {
        guard let device = selected?.device, device.isFocusPointOfInterestSupported || device.isExposurePointOfInterestSupported,
              previewVideoRect.contains(point) else { return }
        var x = (point.x - previewVideoRect.minX) / previewVideoRect.width
        let y = (point.y - previewVideoRect.minY) / previewVideoRect.height
        if image.mirror { x = 1 - x }
        let interest = CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
        guard (try? device.lockForConfiguration()) != nil else { return }
        if device.isFocusPointOfInterestSupported {
            device.focusPointOfInterest = interest
            if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
        }
        if device.isExposurePointOfInterestSupported {
            device.exposurePointOfInterest = interest
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        }
        device.unlockForConfiguration()
        showToast("Focus and exposure point set", symbol: "scope")
    }

    // MARK: Image adjustments

    func autoEnhance() {
        guard engine.status.isRunning else {
            showToast("Start the preview first", symbol: "video.slash")
            return
        }
        engine.analyzeNextFrame { [weak self] average, histogram in
            guard let self, let average else { return }
            var enhanced = self.image
            enhanced.autoEnhance(average: average, histogram: histogram)
            self.image = enhanced
            self.showToast("Auto enhanced — press again to refine", symbol: "wand.and.stars")
        }
    }

    func applyPreset(_ preset: ImagePreset) {
        image = preset.applied(to: image)
        showToast("“\(preset.name)” look applied", symbol: preset.symbol)
    }

    // MARK: Snapshots & recording

    func takeSnapshot() {
        guard engine.status.isRunning else {
            showToast("Start the preview to take a snapshot", symbol: "video.slash")
            return
        }
        let format = Preferences.snapshotFormat
        let url = uniqueURL(in: Preferences.folder(for: .picturesDirectory), extension: format.fileExtension)
        flashToken += 1
        engine.takeSnapshot(.init(format: format, url: url, copyToClipboard: Preferences.copySnapshot) { [weak self] result in
            switch result {
            case .success(let url): self?.showToast("Snapshot saved", symbol: "camera.fill", url: url)
            case .failure(let error): self?.showToast(error.localizedDescription, symbol: "exclamationmark.triangle")
            }
        })
    }

    func toggleRecording() {
        if engine.status.isRecording {
            engine.stopRecording { [weak self] result in
                switch result {
                case .success(let url): self?.showToast("Recording saved", symbol: "film", url: url)
                case .failure(let error): self?.showToast(error.localizedDescription, symbol: "exclamationmark.triangle")
                }
            }
            return
        }
        guard engine.status.isRunning else {
            showToast("Start the preview to record", symbol: "video.slash")
            return
        }
        let url = uniqueURL(in: Preferences.folder(for: .moviesDirectory), extension: "mov")
        let begin: (AVCaptureDevice?) -> Void = { [weak self] microphone in
            guard let self else { return }
            self.engine.startRecording(url: url, codec: Preferences.videoCodec.avCodec, microphone: microphone) { error in
                if let error { self.showToast(error.localizedDescription, symbol: "exclamationmark.triangle") }
            }
        }
        guard Preferences.recordAudio else { return begin(nil) }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                if !granted { self.showToast("Recording without sound: microphone access is off", symbol: "mic.slash") }
                begin(granted ? self.microphone() : nil)
            }
        }
    }

    func microphone() -> AVCaptureDevice? {
        if let id = Preferences.microphoneID, let device = AVCaptureDevice(uniqueID: id) { return device }
        return AVCaptureDevice.default(for: .audio)
    }

    private func uniqueURL(in folder: URL, extension ext: String) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "CamDeck \(formatter.string(from: Date()))"
        var url = folder.appendingPathComponent("\(base).\(ext)")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) (\(counter)).\(ext)")
            counter += 1
        }
        return url
    }

    func showToast(_ text: String, symbol: String = "checkmark.circle", url: URL? = nil) {
        let toast = Toast(text: text, symbol: symbol, url: url)
        self.toast = toast
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.toast?.id == toast.id { self?.toast = nil }
        }
    }

    // MARK: Profiles

    var profilesForSelected: [CameraProfile] { library.profiles(for: selected?.key) }

    func saveProfile(name: String, includeHardware: Bool, includeFormat: Bool, includeImage: Bool, thisCameraOnly: Bool) {
        guard let camera = selected else { return }
        let profile = CameraProfile(
            name: name.trimmingCharacters(in: .whitespaces).isEmpty ? "Profile \(library.profiles.count + 1)" : name,
            cameraKey: thisCameraOnly ? camera.key : nil,
            cameraName: camera.name,
            hardware: includeHardware ? camera.hardware?.snapshot() : nil,
            format: includeFormat ? selectedFormatSpec : nil,
            image: includeImage ? image : nil)
        library.profiles.append(profile)
        saveLibrary()
        showToast("Saved “\(profile.name)”", symbol: "person.crop.rectangle.stack")
    }

    func updateProfile(_ profile: CameraProfile) {
        guard let camera = selected, let index = library.profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        var updated = library.profiles[index]
        if updated.hardware != nil { updated.hardware = camera.hardware?.snapshot() }
        if updated.format != nil { updated.format = selectedFormatSpec }
        if updated.image != nil { updated.image = image }
        library.profiles[index] = updated
        saveLibrary()
        showToast("Updated “\(profile.name)” with the current settings")
    }

    func applyProfile(_ profile: CameraProfile, quietly: Bool = false) {
        guard let camera = selected else { return }
        apply(profile, to: camera)
        if !quietly { showToast("Applied “\(profile.name)”", symbol: "person.crop.rectangle.stack") }
    }

    private func apply(_ profile: CameraProfile, to camera: Camera) {
        if let values = profile.hardware, let hardware = camera.hardware {
            hardware.apply(values) { [weak self] _ in self?.scheduleHardwareSave(camera) }
        }
        if camera.id == selectedID {
            if let spec = profile.format, let match = camera.bestFormat(matching: spec) {
                selectFormat(match.format, frameRate: match.frameRate)
            }
            if let settings = profile.image { image = settings }
        } else {
            if let spec = profile.format { library.lastFormat[camera.key] = spec }
            if let settings = profile.image { library.lastImage[camera.key] = settings }
            saveLibrary()
        }
    }

    func renameProfile(_ profile: CameraProfile, to name: String) {
        guard let index = library.profiles.firstIndex(where: { $0.id == profile.id }), !name.isEmpty else { return }
        library.profiles[index].name = name
        saveLibrary()
    }

    func deleteProfile(_ profile: CameraProfile) {
        library.profiles.removeAll { $0.id == profile.id }
        for (key, id) in library.defaultProfile where id == profile.id { library.defaultProfile[key] = nil }
        saveLibrary()
    }

    func defaultProfileID(for camera: Camera) -> UUID? { library.defaultProfile[camera.key] }

    func setDefaultProfile(_ id: UUID?, for camera: Camera) {
        library.defaultProfile[camera.key] = id
        if id != nil { library.connectAction[camera.key] = .applyProfile }
        saveLibrary()
    }

    func connectAction(for camera: Camera) -> ConnectAction { library.action(for: camera.key) }

    func setConnectAction(_ action: ConnectAction, for camera: Camera) {
        library.connectAction[camera.key] = action
        saveLibrary()
    }

    func exportProfiles(_ profiles: [CameraProfile]) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = profiles.count == 1 ? "\(profiles[0].name).camdeck.json" : "CamDeck Profiles.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try JSONEncoder.camDeck.encode(ProfileExport(profiles: profiles)).write(to: url, options: .atomic)
            showToast("Exported \(profiles.count) profile\(profiles.count == 1 ? "" : "s")", symbol: "square.and.arrow.up", url: url)
        } catch {
            showToast(error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func importProfiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        var imported = 0
        for url in panel.urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            let decoder = JSONDecoder.camDeck
            let profiles = (try? decoder.decode(ProfileExport.self, from: data).profiles)
                ?? (try? decoder.decode([CameraProfile].self, from: data))
                ?? (try? decoder.decode(CameraProfile.self, from: data)).map { [$0] } ?? []
            for var profile in profiles {
                if library.profiles.contains(where: { $0.id == profile.id }) { profile.id = UUID() }
                library.profiles.append(profile)
                imported += 1
            }
        }
        saveLibrary()
        showToast(imported == 0 ? "No profiles found in that file" : "Imported \(imported) profile\(imported == 1 ? "" : "s")",
                  symbol: imported == 0 ? "exclamationmark.triangle" : "square.and.arrow.down")
    }

    // MARK: Automation

    private func applyConnectPolicy(_ camera: Camera) {
        switch library.action(for: camera.key) {
        case .restoreLast:
            if let values = library.lastHardware[camera.key] { camera.hardware?.apply(values) }
        case .applyProfile:
            if let id = library.defaultProfile[camera.key], let profile = library.profiles.first(where: { $0.id == id }) {
                apply(profile, to: camera)
            }
        case .nothing:
            break
        }
    }

    /// What the camera should look like according to the connect policy.
    private func desiredHardware(for camera: Camera) -> [String: [Int]]? {
        switch library.action(for: camera.key) {
        case .restoreLast: return library.lastHardware[camera.key]
        case .applyProfile:
            return library.defaultProfile[camera.key].flatMap { id in library.profiles.first { $0.id == id }?.hardware }
                ?? library.lastHardware[camera.key]
        case .nothing: return nil
        }
    }

    /// Some cameras reset their settings when another app starts streaming; put ours back.
    private func usageChanged(_ camera: Camera) {
        guard camera.isInUseByOtherApp, Preferences.reapplyWhenInUse, let hardware = camera.hardware,
              let desired = desiredHardware(for: camera) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { hardware.apply(desired) }
    }

    // MARK: Persistence

    private func scheduleImageSave() {
        guard let camera = selected else { return }
        imageWork?.cancel()
        let key = camera.key
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.library.lastImage[key] = self.image
            self.saveLibrary()
        }
        imageWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func scheduleHardwareSave(_ camera: Camera) {
        hardwareWork[camera.id]?.cancel()
        let work = DispatchWorkItem { [weak self, weak camera] in
            guard let self, let camera, let hardware = camera.hardware else { return }
            self.library.lastHardware[camera.key] = hardware.snapshot()
            self.saveLibrary()
        }
        hardwareWork[camera.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func saveLibrary() {
        libraryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let snapshot = self?.library else { return }
            DispatchQueue.global(qos: .utility).async { try? snapshot.save() }
        }
        libraryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    // MARK: Hotkeys

    func updateHotkeys() {
        let hotkeys = Hotkeys.shared
        hotkeys.unregisterAll()
        guard Preferences.globalHotkeys else { return }
        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        hotkeys.register(keyCode: kVK_ANSI_Equal, modifiers: modifiers) { [weak self] in self?.zoomStep(1, announce: true) }
        hotkeys.register(keyCode: kVK_ANSI_Minus, modifiers: modifiers) { [weak self] in self?.zoomStep(-1, announce: true) }
        hotkeys.register(keyCode: kVK_ANSI_0, modifiers: modifiers) { [weak self] in self?.resetZoom(announce: true) }
        hotkeys.register(keyCode: kVK_LeftArrow, modifiers: modifiers) { [weak self] in self?.panStep(dx: -1, dy: 0, announce: true) }
        hotkeys.register(keyCode: kVK_RightArrow, modifiers: modifiers) { [weak self] in self?.panStep(dx: 1, dy: 0, announce: true) }
        hotkeys.register(keyCode: kVK_UpArrow, modifiers: modifiers) { [weak self] in self?.panStep(dx: 0, dy: 1, announce: true) }
        hotkeys.register(keyCode: kVK_DownArrow, modifiers: modifiers) { [weak self] in self?.panStep(dx: 0, dy: -1, announce: true) }
        hotkeys.register(keyCode: kVK_ANSI_S, modifiers: modifiers) { [weak self] in self?.takeSnapshot() }
        let numberKeys = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        for (index, key) in numberKeys.enumerated() {
            hotkeys.register(keyCode: key, modifiers: modifiers) { [weak self] in
                guard let self, let profile = self.profilesForSelected[safe: index] else { return }
                self.applyProfile(profile, quietly: true)
                HUD.shared.show(symbol: "person.crop.rectangle.stack", title: profile.name, detail: self.selected?.name)
            }
        }
    }

    // MARK: Menu bar

    var menuBarSymbol: String {
        if engine.status.isRecording { return "record.circle.fill" }
        if virtualCamera.isConsumerActive { return "video.fill" }
        return cameras.contains(where: \.isInUseByOtherApp) ? "web.camera.fill" : "web.camera"
    }

    // MARK: Diagnostics

    func diagnostics(for camera: Camera) -> String {
        var lines = [
            "CamDeck diagnostics — \(Date().formatted(date: .abbreviated, time: .standard))",
            "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "",
            "Camera: \(camera.name)",
            "Kind: \(camera.kind.label)",
            "Manufacturer: \(camera.device.manufacturer)",
            "Model ID: \(camera.device.modelID)",
            "Unique ID: \(camera.device.uniqueID)",
            "In use by another app: \(camera.isInUseByOtherApp ? "yes" : "no")",
        ]
        if let usb = camera.usb {
            lines += [
                "",
                "USB \(usb.usbID) · location 0x\(String(usb.locationID, radix: 16)) · serial \(usb.serialNumber.isEmpty ? "–" : usb.serialNumber)",
                "Vendor: \(usb.vendorName) · Product: \(usb.productName) · firmware \(usb.firmwareString)",
                "UVC \(usb.uvcVersionString) · camera terminal \(usb.cameraTerminalID) (0x\(String(usb.cameraControlBitmap, radix: 16))) · processing unit \(usb.processingUnitID) (0x\(String(usb.processingControlBitmap, radix: 16)))",
            ]
            for unit in usb.extensionUnits {
                lines.append("Extension unit \(unit.unitID): \(unit.guid), \(unit.controlCount) controls")
            }
            if let hardware = camera.hardware {
                lines.append("")
                for control in hardware.controls {
                    let r = control.reading
                    let fmt = { (v: [Int]?) in v.map { $0.map(String.init).joined(separator: "/") } ?? "–" }
                    lines.append("\(control.id): \(fmt(control.value)) [min \(fmt(r.minimum)) max \(fmt(r.maximum)) step \(fmt(r.resolution)) default \(fmt(r.defaultValue)) info 0x\(String(r.info, radix: 16))]")
                }
            }
        }
        lines.append("")
        for format in camera.formats {
            lines.append("Format \(format.resolutionLabel) \(format.pixelFormat) \(format.frameRates.map { String(format: "%g", $0) }.joined(separator: "/")) fps")
        }
        return lines.joined(separator: "\n")
    }
}

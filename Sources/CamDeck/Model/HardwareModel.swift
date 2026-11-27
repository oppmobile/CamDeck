import CamDeckKit
import Foundation
import Observation

/// Live state of one UVC control as the UI sees it.
@Observable
final class ControlState: Identifiable {
    let spec: UVCControlSpec
    var reading: UVCControlReading
    var value: [Int]
    var error: String?

    init(spec: UVCControlSpec, reading: UVCControlReading) {
        self.spec = spec
        self.reading = reading
        value = reading.current
    }

    var id: String { spec.id }
    var range: ClosedRange<Int>? { reading.range() }
    func range(_ component: Int) -> ClosedRange<Int>? { reading.range(component) }
    var step: Int { reading.step() }
    var defaultValue: [Int]? { reading.defaultValue }
    var isAtDefault: Bool { defaultValue.map { $0 == value } ?? true }
    var canSet: Bool { reading.supportsSet }
    var text: String { UVCFormat.describe(spec, value, reading: reading) }

    /// 0...1 position of the first component within its range.
    var fraction: Double {
        guard let range else { return 0 }
        return Double((value.first ?? range.lowerBound) - range.lowerBound) / Double(range.upperBound - range.lowerBound)
    }
}

/// The UVC hardware controls of one camera. Writes are coalesced per control so
/// dragging a slider never queues up stale USB requests.
@Observable
final class HardwareModel {
    let device: UVCDevice
    private(set) var controls: [ControlState] = []
    private(set) var isLoaded = false

    @ObservationIgnored var onUserChange: (() -> Void)?
    @ObservationIgnored private let queue: DispatchQueue
    @ObservationIgnored private var pending: [String: [Int]] = [:]
    @ObservationIgnored private var inFlight: Set<String> = []

    init(device: UVCDevice) {
        self.device = device
        queue = DispatchQueue(label: "camdeck.uvc.\(device.id)", qos: .userInitiated)
    }

    func control(_ id: String) -> ControlState? { controls.first { $0.id == id } }

    /// Hardware zoom, preferring true optical zoom over the camera's digital multiplier.
    var zoomControl: ControlState? {
        [control("zoom"), control("digitalMultiplier")].compactMap { $0 }.first { $0.canSet && $0.range != nil }
    }

    var panTiltControl: ControlState? { control("panTilt").flatMap { $0.canSet ? $0 : nil } }

    func controls(in group: UVCControlGroup) -> [ControlState] { controls.filter { $0.spec.group == group } }

    /// Whether an automatic mode currently drives this control (many cameras don't flag it in GET_INFO).
    func isAutomatic(_ control: ControlState) -> Bool {
        if control.reading.disabledByAutomaticMode { return true }
        guard let governorID = control.spec.governedBy, let governor = self.control(governorID) else { return false }
        return UVCControlCatalog.isAutomatic(governor.spec, value: governor.value, governing: control.spec)
    }

    func isEditable(_ control: ControlState) -> Bool { control.canSet && !isAutomatic(control) }

    // MARK: Reading

    func load(completion: (() -> Void)? = nil) {
        let device = self.device
        queue.async {
            let readings = device.supportedControls.compactMap { spec in (try? device.read(spec)).map { (spec, $0) } }
            DispatchQueue.main.async {
                self.controls = readings.map { ControlState(spec: $0.0, reading: $0.1) }
                self.isLoaded = true
                completion?()
            }
        }
    }

    /// Re-reads values and capability flags, leaving controls with writes in flight alone.
    func refresh(_ ids: [String]? = nil, completion: (() -> Void)? = nil) {
        let targets = controls.filter { ids?.contains($0.id) ?? true }
        guard !targets.isEmpty else { completion?(); return }
        let device = self.device
        queue.async {
            let results = targets.map { ($0, try? device.readInfo($0.spec), try? device.readCurrent($0.spec)) }
            DispatchQueue.main.async {
                for (control, info, value) in results {
                    if let info { control.reading.info = info }
                    guard let value, self.pending[control.id] == nil, !self.inFlight.contains(control.id) else { continue }
                    control.reading.current = value
                    if control.value != value { control.value = value }
                }
                completion?()
            }
        }
    }

    /// Polls values the camera changes by itself (anything under automatic control).
    func pollAutomaticValues() {
        let ids = controls.filter { isAutomatic($0) || $0.reading.autoUpdates }.map(\.id)
        if !ids.isEmpty { refresh(ids) }
    }

    // MARK: Writing

    func set(_ id: String, _ value: [Int], byUser: Bool = true) {
        guard let control = control(id) else { return }
        let normalized = control.reading.normalized(value)
        guard normalized != control.value || control.error != nil else { return }
        control.value = normalized
        pending[id] = normalized
        if byUser { onUserChange?() }
        pump(id)
    }

    private func pump(_ id: String) {
        guard !inFlight.contains(id), let value = pending.removeValue(forKey: id), let control = control(id) else { return }
        inFlight.insert(id)
        let device = self.device
        let spec = control.spec
        queue.async {
            var failure: Error?
            do { try device.write(spec, value) } catch { failure = error }
            DispatchQueue.main.async {
                self.inFlight.remove(id)
                control.error = failure?.localizedDescription
                if self.pending[id] != nil {
                    self.pump(id)
                    return
                }
                control.reading.current = value
                var toRefresh: [String] = failure == nil ? [] : [id]
                if spec.isAutomation { toRefresh += [id] + UVCControlCatalog.dependents(of: spec).map(\.id) }
                if !toRefresh.isEmpty { self.refresh(toRefresh) }
            }
        }
    }

    /// Current values of every settable control, as stored in profiles.
    func snapshot() -> [String: [Int]] {
        Dictionary(uniqueKeysWithValues: controls.filter { $0.canSet && $0.spec.isPersistable }.map { ($0.id, $0.value) })
    }

    /// Applies values in the safe order (automatic modes first) and skips ones that already match.
    func apply(_ values: [String: [Int]], completion: (([String: Error]) -> Void)? = nil) {
        guard !values.isEmpty else { completion?([:]); return }
        let device = self.device
        queue.async {
            let failures = device.apply(values)
            DispatchQueue.main.async { self.refresh { completion?(failures) } }
        }
    }

    func resetToDefaults(completion: (() -> Void)? = nil) {
        let device = self.device
        queue.async {
            device.resetToDefaults()
            DispatchQueue.main.async { self.refresh { completion?() } }
        }
    }

    func resetToDefault(_ id: String) {
        guard let control = control(id), let defaultValue = control.defaultValue else { return }
        set(id, defaultValue)
    }

    // MARK: Extension units

    func inspectExtensionUnits(completion: @escaping ([(UVCExtensionUnit, [UVCDevice.ExtensionControlDump])]) -> Void) {
        let device = self.device
        queue.async {
            let result = device.extensionUnits.map { ($0, device.inspect($0)) }
            DispatchQueue.main.async { completion(result) }
        }
    }
}

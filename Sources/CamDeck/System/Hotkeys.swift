import Carbon.HIToolbox
import Foundation

/// System-wide keyboard shortcuts via Carbon's RegisterEventHotKey, which works
/// while other apps (like a video call) are in front and needs no Accessibility permission.
final class Hotkeys {
    static let shared = Hotkeys()

    private var references: [EventHotKeyRef] = []
    private var actions: [UInt32: () -> Void] = [:]
    private var handler: EventHandlerRef?
    private var nextID: UInt32 = 1
    private let signature: OSType = 0x4344_4B59 // 'CDKY'

    private init() {}

    func register(keyCode: Int, modifiers: UInt32, action: @escaping () -> Void) {
        installHandlerIfNeeded()
        let id = nextID
        nextID += 1
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(keyCode), modifiers, EventHotKeyID(signature: signature, id: id),
                                         GetApplicationEventTarget(), 0, &reference)
        guard status == noErr, let reference else { return }
        references.append(reference)
        actions[id] = action
    }

    func unregisterAll() {
        references.forEach { UnregisterEventHotKey($0) }
        references.removeAll()
        actions.removeAll()
    }

    fileprivate func fire(_ id: UInt32) {
        guard let action = actions[id] else { return }
        DispatchQueue.main.async(execute: action)
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            if status == noErr { Hotkeys.shared.fire(hotKeyID.id) }
            return noErr
        }, 1, &eventType, nil, &handler)
    }

    /// The shortcuts CamDeck registers, for display in Settings and the menu bar.
    static let descriptions: [(keys: String, action: String)] = [
        ("⌃⌥⌘ =", "Zoom in"),
        ("⌃⌥⌘ −", "Zoom out"),
        ("⌃⌥⌘ 0", "Reset zoom and framing"),
        ("⌃⌥⌘ ← → ↑ ↓", "Pan and tilt"),
        ("⌃⌥⌘ S", "Take a snapshot"),
        ("⌃⌥⌘ 1…9", "Apply profile 1–9"),
    ]
}

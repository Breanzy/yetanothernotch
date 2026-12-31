import AppKit
import Carbon.HIToolbox

/// A shortcut the user recorded: a key combination or an extra mouse button.
struct Hotkey: Codable, Equatable {
    enum Trigger: Codable, Equatable { case key(UInt16), mouse(Int) }

    var trigger: Trigger
    /// `NSEvent.ModifierFlags` raw value, limited to ⌃⌥⇧⌘.
    var modifiers: UInt
    /// How it's shown, e.g. "⇧⌘V" or "Mouse 4". Captured when recording.
    var label: String

    static let modifierMask: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    /// `nil` if the event can't be a shortcut: plain typing keys would stop working everywhere.
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(Self.modifierMask)
        let name: String
        switch event.type {
        case .keyDown:
            let isFunctionKey = Self.functionKeys[Int(event.keyCode)] != nil
            guard isFunctionKey || !flags.isDisjoint(with: [.control, .option, .command]) else { return nil }
            trigger = .key(event.keyCode)
            name = Self.keyName(event)
        case .otherMouseDown:
            trigger = .mouse(event.buttonNumber)
            name = event.buttonNumber == 2 ? "Middle click" : "Mouse \(event.buttonNumber + 1)"
        default:
            return nil
        }
        modifiers = flags.rawValue
        var prefix = ""
        if flags.contains(.control) { prefix += "⌃" }
        if flags.contains(.option) { prefix += "⌥" }
        if flags.contains(.shift) { prefix += "⇧" }
        if flags.contains(.command) { prefix += "⌘" }
        label = prefix + (prefix.isEmpty || event.type == .keyDown ? "" : " ") + name
    }

    func matchesMouse(_ event: NSEvent) -> Bool {
        trigger == .mouse(event.buttonNumber)
            && event.modifierFlags.intersection(Self.modifierMask).rawValue == modifiers
    }

    var carbonModifiers: UInt32 {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        var out = 0
        if flags.contains(.control) { out |= controlKey }
        if flags.contains(.option) { out |= optionKey }
        if flags.contains(.shift) { out |= shiftKey }
        if flags.contains(.command) { out |= cmdKey }
        return UInt32(out)
    }

    private static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
        kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19",
    ]
    private static let namedKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥", kVK_Delete: "⌫",
        kVK_ForwardDelete: "⌦", kVK_Escape: "⎋", kVK_LeftArrow: "←", kVK_RightArrow: "→",
        kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
    ]

    private static func keyName(_ event: NSEvent) -> String {
        let code = Int(event.keyCode)
        return functionKeys[code] ?? namedKeys[code]
            ?? event.characters(byApplyingModifiers: [])?.uppercased() ?? "Key \(code)"
    }
}

/// Listens for one shortcut system-wide. Keys use Carbon hotkeys and mouse buttons use an event
/// monitor; neither needs the Accessibility permission. A monitor can only watch, so a mouse
/// button also keeps doing whatever it does in the app under the pointer.
@MainActor
final class HotkeyListener {
    var onPress: (() -> Void)?
    private var keyRef: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var monitors: [Any] = []

    /// False if macOS refused it (another app owns the combination).
    @discardableResult
    func listen(for hotkey: Hotkey?) -> Bool {
        stop()
        guard let hotkey else { return true }
        switch hotkey.trigger {
        case .key(let code):
            installHandler()
            let id = EventHotKeyID(signature: 0x49534C54, id: 1) // "ISLT"
            return RegisterEventHotKey(UInt32(code), hotkey.carbonModifiers, id,
                                       GetApplicationEventTarget(), 0, &keyRef) == noErr
        case .mouse:
            if let m = NSEvent.addGlobalMonitorForEvents(matching: .otherMouseDown, handler: { [weak self] event in
                MainActor.assumeIsolated { if hotkey.matchesMouse(event) { self?.onPress?() } }
            }) { monitors.append(m) }
            if let m = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown, handler: { [weak self] event in
                let hit = hotkey.matchesMouse(event)
                MainActor.assumeIsolated { if hit { self?.onPress?() } }
                return hit ? nil : event
            }) { monitors.append(m) }
            return true
        }
    }

    private func stop() {
        if let keyRef { UnregisterEventHotKey(keyRef) }
        keyRef = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }

    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return noErr }
            let listener = Unmanaged<HotkeyListener>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { listener.onPress?() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
}

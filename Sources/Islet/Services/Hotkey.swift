import AppKit
import Carbon.HIToolbox

/// A key combination the user recorded.
struct Hotkey: Codable, Equatable {
    var keyCode: UInt16
    /// `NSEvent.ModifierFlags` raw value, limited to ⌃⌥⇧⌘.
    var modifiers: UInt
    /// How it's shown, e.g. "⇧⌘V". Captured when recording.
    var label: String

    static let modifierMask: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    static let clipboardDefault = Hotkey(
        keyCode: UInt16(kVK_ANSI_V), modifiers: NSEvent.ModifierFlags([.control, .command]).rawValue, label: "⌃⌘V")

    init(keyCode: UInt16, modifiers: UInt, label: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.label = label
    }

    /// `nil` if the keys can't be a shortcut: plain typing keys would stop working everywhere.
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(Self.modifierMask)
        let isFunctionKey = Self.functionKeys[Int(event.keyCode)] != nil
        guard isFunctionKey || !flags.isDisjoint(with: [.control, .option, .command]) else { return nil }
        var prefix = ""
        if flags.contains(.control) { prefix += "⌃" }
        if flags.contains(.option) { prefix += "⌥" }
        if flags.contains(.shift) { prefix += "⇧" }
        if flags.contains(.command) { prefix += "⌘" }
        self.init(keyCode: event.keyCode, modifiers: flags.rawValue, label: prefix + Self.keyName(event))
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

/// Listens for one shortcut system-wide with a Carbon hotkey, which doesn't need the
/// Accessibility permission.
@MainActor
final class HotkeyListener {
    var onPress: (() -> Void)?
    private var keyRef: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// False if macOS refused it (another app owns the combination).
    @discardableResult
    func listen(for hotkey: Hotkey?) -> Bool {
        if let keyRef { UnregisterEventHotKey(keyRef) }
        keyRef = nil
        guard let hotkey else { return true }
        installHandler()
        let id = EventHotKeyID(signature: 0x49534C54, id: 1) // "ISLT"
        return RegisterEventHotKey(UInt32(hotkey.keyCode), hotkey.carbonModifiers, id,
                                   GetApplicationEventTarget(), 0, &keyRef) == noErr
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

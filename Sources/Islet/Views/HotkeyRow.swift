import SwiftUI

/// Settings row for the shortcut that opens the clipboard: a switch, and the keys (click to change).
struct HotkeyRow: View {
    @EnvironmentObject var settings: AppSettings
    @ViewState private var monitor: Any?

    var body: some View {
        SwitchRow(icon: "command", title: "Keyboard shortcut", note: note,
                  noteIsWarning: settings.hotkeyRefused && monitor == nil,
                  help: "Opens the clipboard from any app. Press it again, press Esc or click elsewhere to close it.",
                  isOn: $settings.clipboardHotkeyOn) {
            SmallButton(title: monitor != nil ? "Cancel" : settings.clipboardHotkey.label) {
                monitor == nil ? record() : finish()
            }
            .help("Click to change the keys")
        }
        .onDisappear { finish() }
    }

    private var note: String {
        if monitor != nil { return "Press the new keys, with ⌘, ⌃ or ⌥ (Esc cancels)" }
        if settings.hotkeyRefused { return "Another app already uses these keys. Click them to pick others." }
        return "Opens the clipboard from any app. Click the keys to change them."
    }

    private func record() {
        settings.isRecordingHotkey = true // so pressing the current shortcut doesn't trigger it
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                if let hotkey = Hotkey(event: event) {
                    settings.clipboardHotkey = hotkey
                    settings.clipboardHotkeyOn = true
                    finish()
                } else if event.keyCode == 53 {
                    finish()
                } else {
                    NSSound.beep()
                }
            }
            return nil
        }
    }

    private func finish() {
        guard let m = monitor else { return }
        NSEvent.removeMonitor(m)
        monitor = nil
        settings.isRecordingHotkey = false
    }
}

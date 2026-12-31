import SwiftUI

/// Settings row that records the shortcut for opening the clipboard.
struct HotkeyRow: View {
    @EnvironmentObject var settings: AppSettings
    @ViewState private var monitor: Any?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "command")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.1)))
            VStack(alignment: .leading, spacing: 0) {
                Text("Open with a shortcut").font(.system(size: 12, weight: .medium))
                if let note {
                    Text(note)
                        .font(.system(size: 9.5))
                        .foregroundStyle(settings.hotkeyRefused && monitor == nil ? Color.orange : .white.opacity(0.45))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if monitor == nil, settings.clipboardHotkey != nil {
                SmallButton(title: "Remove") { settings.clipboardHotkey = nil }
            }
            SmallButton(title: monitor != nil ? "Cancel" : (settings.clipboardHotkey?.label ?? "Record…")) {
                monitor == nil ? record() : finish()
            }
        }
        .frame(height: 30)
        .help("Opens the clipboard from any app. Press it again, press Esc or click elsewhere to close it.")
        .onDisappear { finish() }
    }

    private var note: String? {
        if monitor != nil { return "Press a key combination, or an extra mouse button" }
        if settings.hotkeyRefused { return "Another app already uses this one. Pick a different shortcut." }
        if case .mouse = settings.clipboardHotkey?.trigger { return "The app under the pointer gets this click too." }
        return "A key combination or a mouse button, from any app"
    }

    private func record() {
        settings.isRecordingHotkey = true // so pressing the current shortcut doesn't trigger it
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown]) { event in
            MainActor.assumeIsolated {
                if event.type == .keyDown, event.keyCode == 53 {
                    finish()
                } else if let hotkey = Hotkey(event: event) {
                    settings.clipboardHotkey = hotkey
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

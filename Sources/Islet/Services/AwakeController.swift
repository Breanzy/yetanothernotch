import AppKit
import IOKit.pwr_mgt
import SwiftUI

/// "Keep Awake" mode: stops the display and the Mac from idle-sleeping, and keeps the screen
/// saver / idle lock from kicking in, for a chosen duration or until turned off.
///
/// Uses the standard power-management assertions (the same mechanism as `caffeinate`), plus a
/// periodic "user is active" declaration so the idle screen saver and lock timer never fire.
/// It can't stop a manual lock (⌃⌘Q). Closing the lid is covered only with `lidClosedToo`, which
/// needs a system setting rather than an assertion (see `LidSleepBlocker`).
@MainActor
final class AwakeController: ObservableObject {
    @Published private(set) var isOn = false
    /// When awake mode ends on its own; `nil` while on means "until turned off".
    @Published private(set) var endsAt: Date?

    /// The user's choice: Keep Awake also covers a closed lid. Remembered between launches.
    @Published private(set) var lidClosedToo = UserDefaults.standard.bool(forKey: "awake.lidClosed")
    /// Whether closing the lid right now would really leave the Mac running.
    @Published private(set) var lidActive = false

    /// On battery at or below this level, lid-closed mode gives up and lets the Mac sleep.
    static let lowBatteryLevel = 10

    /// `nil` = indefinitely.
    static let durations: [TimeInterval?] = [nil, 30 * 60, 60 * 60, 2 * 3600, 4 * 3600, 8 * 3600]

    private var displayAssertion: IOPMAssertionID = 0
    private var systemAssertion: IOPMAssertionID = 0
    private var activityAssertion: IOPMAssertionID = 0
    private var activityTimer: Timer?
    private var endTimer: Timer?
    private let reason = "Islet Keep Awake" as CFString
    private let lidBlocker = LidSleepBlocker()
    private let lidMonitor = LidMonitor()
    private var safetyTimer: Timer?

    init() {
        lidBlocker.onActiveChange = { [weak self] in self?.lidActiveChanged($0) }
        lidBlocker.onFailure = { [weak self] in self?.lidFailed($0) }
        lidMonitor.onChange = { [weak self] _ in self?.lidMoved() }
    }

    func toggle() {
        isOn ? stop() : start(for: nil)
    }

    func start(for duration: TimeInterval?) {
        releaseAll()
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &systemAssertion)
        keepDisplayOn()

        if let duration {
            let end = Date().addingTimeInterval(duration)
            endsAt = end
            let e = Timer(fire: end, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            }
            RunLoop.main.add(e, forMode: .common)
            endTimer = e
        } else {
            endsAt = nil
        }
        isOn = true
        lidBlocker.setBlocked(lidClosedToo)
    }

    func stop() {
        let carriedClosed = lidActive && isCarriedClosed
        releaseAll()
        isOn = false
        endsAt = nil
        // The lid closed earlier, so macOS won't react to it again: put the Mac to sleep ourselves,
        // once the setting that blocks sleep is off.
        lidBlocker.setBlocked(false) { if carriedClosed { Self.pmset("sleepnow") } }
    }

    private func keepDisplayOn() {
        guard activityTimer == nil else { return }
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &displayAssertion)
        declareActivity()
        // Re-declaring activity resets the idle timer that starts the screen saver / lock.
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.declareActivity() }
        }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        activityTimer = t
    }

    private func letDisplaySleep() {
        activityTimer?.invalidate(); activityTimer = nil
        for id in [displayAssertion, activityAssertion] where id != 0 { IOPMAssertionRelease(id) }
        displayAssertion = 0; activityAssertion = 0
    }

    // MARK: - Lid closed

    /// Turning it on also turns Keep Awake on; turning it off leaves Keep Awake running.
    func setLidClosedToo(_ on: Bool) {
        lidClosedToo = on
        UserDefaults.standard.set(on, forKey: "awake.lidClosed")
        if on && !isOn { start(for: nil) } else { lidBlocker.setBlocked(on && isOn) }
    }

    func recoverFromCrash() { lidBlocker.recoverIfNeeded() }
    func shutDown() { lidBlocker.shutDown() }

    private var isCarriedClosed: Bool { LidMonitor.readClosed() && !LidMonitor.hasExternalDisplay }

    private func lidActiveChanged(_ active: Bool) {
        lidActive = active
        safetyTimer?.invalidate(); safetyTimer = nil
        guard active else {
            lidMonitor.stop()
            if isOn { keepDisplayOn() }
            return
        }
        lidMonitor.start()
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSafety() }
        }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        safetyTimer = t
        checkSafety()
    }

    /// Lid shut: nobody can see the display, so turn it off (this also locks, if the user has
    /// that set) and let the rest of the Mac keep running. Lid open: back to normal.
    private func lidMoved() {
        guard isOn, lidActive else { return }
        if isCarriedClosed {
            letDisplaySleep()
            Self.pmset("displaysleepnow")
        } else {
            keepDisplayOn()
        }
    }

    private func checkSafety() {
        lidMonitor.refresh() // in case a notification was missed
        guard isCarriedClosed else { return }
        if Self.mustSleep(battery: BatteryInfo.read(), thermal: ProcessInfo.processInfo.thermalState) { stop() }
    }

    static func mustSleep(battery: BatteryInfo?, thermal: ProcessInfo.ThermalState) -> Bool {
        if thermal == .critical { return true }
        guard let battery, !battery.isPluggedIn else { return false }
        return battery.level <= lowBatteryLevel
    }

    private func lidFailed(_ failure: LidSleepBlocker.Failure) {
        lidClosedToo = false
        UserDefaults.standard.set(false, forKey: "awake.lidClosed")
        guard case .failed(let message) = failure else { return }
        let alert = NSAlert()
        alert.messageText = "Couldn't keep the Mac awake with the lid closed"
        alert.informativeText = message + "\n\nKeep Awake still works while the lid is open."
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private static func pmset(_ command: String) {
        DispatchQueue.global(qos: .userInitiated).async { LidSleepBlocker.run("/usr/bin/pmset", [command]) }
    }

    private func declareActivity() {
        IOPMAssertionDeclareUserActivity(reason, kIOPMUserActiveLocal, &activityAssertion)
    }

    private func releaseAll() {
        letDisplaySleep()
        endTimer?.invalidate(); endTimer = nil
        if systemAssertion != 0 { IOPMAssertionRelease(systemAssertion) }
        systemAssertion = 0
    }

    // MARK: - Labels

    static func label(for duration: TimeInterval?) -> String {
        guard let duration else { return "Indefinitely" }
        let minutes = Int(duration / 60)
        if minutes < 60 { return "\(minutes) minutes" }
        return minutes == 60 ? "1 hour" : "\(minutes / 60) hours"
    }

    func remainingText(at date: Date = Date()) -> String {
        guard isOn else { return "Off" }
        guard let endsAt else { return "Until off" }
        let s = max(0, Int(endsAt.timeIntervalSince(date)))
        if s >= 3600 { return "\(s / 3600)h \((s % 3600) / 60)m left" }
        return "\(max(1, s / 60))m left"
    }
}

// MARK: - Home tile

struct AwakeTile: View {
    @EnvironmentObject var awake: AwakeController
    @EnvironmentObject var themes: ThemeStore
    @ViewState private var hovering = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(awake.isOn ? themes.accent.opacity(hovering ? 0.32 : 0.24)
                                 : Color.white.opacity(hovering ? 0.12 : 0.07))

            VStack(spacing: 5) {
                SymbolImage(awake.isOn ? "cup.and.heat.waves.fill" : "cup.and.saucer")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(awake.isOn ? themes.accent : .white.opacity(0.6))
                    .frame(height: 28)
                Text(awake.isOn ? "Awake" : "Keep Awake")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(awake.isOn ? 1 : 0.7))
                TimelineView(.periodic(from: .now, by: awake.endsAt == nil ? 3600 : 30)) { ctx in
                    Text(awake.remainingText(at: ctx.date))
                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.5))
                }
                HStack(spacing: 6) {
                    MenuIconButton(symbol: "clock", help: "Keep awake for…") { [awake] in
                        let menu = NSMenu()
                        for duration in AwakeController.durations {
                            menu.addItem(ClosureMenuItem(AwakeController.label(for: duration)) { awake.start(for: duration) })
                        }
                        if awake.isOn {
                            menu.addItem(.separator())
                            menu.addItem(ClosureMenuItem("Turn Off") { awake.stop() })
                        }
                        return menu
                    }
                    LidButton()
                }
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .hoverState($hovering)
        .onTapGesture { withAnimation(Animation.snappy(duration: 0.2).scaled) { awake.toggle() } }
        .animation(Animation.snappy(duration: 0.2).scaled, value: awake.isOn)
        .help(awake.isOn ? "Click to let your Mac sleep again"
                         : "Click to keep your Mac awake (no sleep, screen saver or auto-lock)")
    }
}

/// Switches "also with the lid closed". Filled only when closing the lid is really safe.
private struct LidButton: View {
    @EnvironmentObject var awake: AwakeController
    @EnvironmentObject var themes: ThemeStore
    @ViewState private var hovering = false

    var body: some View {
        Button { awake.setLidClosedToo(!awake.lidClosedToo) } label: {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(awake.lidActive ? themes.onAccent : (awake.lidClosedToo ? themes.accent : .white))
                .frame(width: 24, height: 24)
                .background(Circle().fill(awake.lidActive ? themes.accent : Color.white.opacity(hovering ? 0.2 : 0.12)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverState($hovering)
        .help(awake.lidActive ? "You can close the lid: your Mac stays awake. Click to turn this off"
              : awake.lidClosedToo ? "Keep Awake will also cover a closed lid. Click to turn this off"
              : "Also stay awake with the lid closed")
        .accessibilityLabel("Stay awake with the lid closed")
        .accessibilityValue(awake.lidClosedToo ? "On" : "Off")
    }
}

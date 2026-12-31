import AppKit
import CoreGraphics
import IOKit
import IOKit.pwr_mgt

/// Keeps the Mac running with its lid closed, by switching the system-wide `disablesleep` power
/// setting. Power assertions can't do this: macOS ignores them when the lid closes.
///
/// The setting needs root, so the first use installs a sudoers rule (one admin prompt) that allows
/// exactly two commands: `pmset -a disablesleep 1` and `… 0`. Without it, turning the setting
/// back off (timer, low battery, heat) would need a password while the lid is shut.
///
/// `disablesleep` outlives the process, so it is undone in three places: `setBlocked(false)`,
/// a watchdog shell that notices Islet dying, and `recoverIfNeeded()` on the next launch.
@MainActor
final class LidSleepBlocker {
    enum Failure: Error { case cancelled, failed(String) }

    /// Called on failure; the blocker has already gone back to "not wanted".
    var onFailure: ((Failure) -> Void)?
    var onActiveChange: ((Bool) -> Void)?

    private(set) var isActive = false {
        didSet { if isActive != oldValue { onActiveChange?(isActive) } }
    }
    private var wanted = false
    private var installing = false
    private var watchdog: Process?
    private var watchdogPipe: Pipe?
    /// Serial, so an "off" always lands after the "on" it follows.
    private let queue = DispatchQueue(label: "app.islet.lid-sleep")

    /// Set while the system setting may be on because of us.
    private static let dirtyKey = "awake.lidSleepDisabled"
    nonisolated private static let rulePath = "/etc/sudoers.d/islet-lid-awake"

    /// `whenOff` runs once sleep is really allowed again (only when turning off).
    func setBlocked(_ on: Bool, whenOff: (() -> Void)? = nil) {
        guard on != wanted else { return }
        wanted = on
        if on { enable(mayInstall: true) } else { disable(whenOff: whenOff) }
    }

    /// Undo a setting left behind by a crash or a forced shutdown.
    func recoverIfNeeded() {
        guard UserDefaults.standard.bool(forKey: Self.dirtyKey) else { return }
        disable()
    }

    /// Blocks until the setting is off; for app termination.
    func shutDown() {
        wanted = false
        guard UserDefaults.standard.bool(forKey: Self.dirtyKey) else { return }
        // On failure keep the flag (so the next launch retries) and leave the watchdog to try too.
        if queue.sync(execute: { Self.setDisableSleep(false) }) {
            stopWatchdog()
            UserDefaults.standard.set(false, forKey: Self.dirtyKey)
        }
    }

    private func enable(mayInstall: Bool) {
        UserDefaults.standard.set(true, forKey: Self.dirtyKey)
        startWatchdog()
        queue.async {
            let ok = Self.setDisableSleep(true)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.wanted else { return }
                    if ok {
                        self.isActive = true
                    } else if mayInstall {
                        self.install()
                    } else {
                        self.fail(.failed("macOS didn't accept the setting."))
                    }
                }
            }
        }
    }

    private func disable(whenOff: (() -> Void)? = nil) {
        isActive = false
        stopWatchdog()
        queue.async {
            let ok = Self.setDisableSleep(false)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard ok, !self.wanted else { return }
                    UserDefaults.standard.set(false, forKey: Self.dirtyKey)
                    whenOff?()
                }
            }
        }
    }

    private func fail(_ failure: Failure) {
        wanted = false
        disable()
        onFailure?(failure)
    }

    // MARK: - One-time permission

    private func install() {
        guard !installing else { return }
        installing = true
        defer { installing = false }

        let alert = NSAlert()
        alert.messageText = "Keep your Mac awake with the lid closed?"
        alert.informativeText = """
            macOS needs your password once. Islet will then be allowed to switch lid sleep on and off, and nothing else.

            A closed Mac still uses battery and gets warm, so avoid sealing it in a tight bag. \
            Islet lets it sleep again at \(AwakeController.lowBatteryLevel)% battery or if it overheats.
            """
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        let accepted = alert.runModal() == .alertFirstButtonReturn
        guard wanted else { return } // turned off while the alert was up
        guard accepted else { return fail(.cancelled) }

        let uid = getuid()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.installRule(uid: uid)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.wanted else { return }
                    if let result { self.fail(result) } else { self.enable(mayInstall: false) }
                }
            }
        }
    }

    /// The rule names the user by uid, so no user-controlled text ends up in a root shell.
    nonisolated static func rule(uid: uid_t) -> String {
        "#\(uid) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
    }

    /// Validates the rule with visudo before moving it into place: a broken file would break sudo.
    /// (sudo skips names containing a dot, so the temporary file is never read.)
    nonisolated private static func installRule(uid: uid_t) -> Failure? {
        let shell = "mkdir -p /etc/sudoers.d && t=$(mktemp /etc/sudoers.d/.islet.XXXXXX) && "
            + "{ echo '\(rule(uid: uid))' > $t && /usr/sbin/visudo -cf $t && chown root:wheel $t && "
            + "chmod 440 $t && mv -f $t \(rulePath) || { rm -f $t; exit 1; }; }"
        let script = "do shell script \"\(shell)\" with prompt "
            + "\"Islet wants to keep your Mac awake with the lid closed.\" with administrator privileges"
        let (status, error) = run("/usr/bin/osascript", ["-e", script])
        if status == 0 { return nil }
        return error.contains("-128") ? .cancelled : .failed(error)
    }

    // MARK: - System setting

    /// Runs pmset, then checks that the kernel really picked the setting up.
    nonisolated private static func setDisableSleep(_ on: Bool) -> Bool {
        guard run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]).status == 0
        else { return false }
        for _ in 0..<20 {
            if rootDomainFlag("SleepDisabled") == on { return true }
            usleep(100_000)
        }
        return false
    }

    /// The shell blocks on a pipe only Islet holds open. If Islet dies in any way the pipe
    /// closes and the shell turns the setting off.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        let pipe = Pipe()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "trap '' HUP; read _; exec /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0"]
        p.standardInput = pipe
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        watchdog = p
        watchdogPipe = pipe
    }

    private func stopWatchdog() {
        watchdog?.terminate() // before the pipe closes, so it doesn't fire
        watchdog?.waitUntilExit()
        watchdog = nil
        watchdogPipe = nil
    }

    @discardableResult
    nonisolated static func run(_ path: String, _ args: [String]) -> (status: Int32, error: String) {
        let p = Process()
        let err = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    nonisolated static func rootDomainFlag(_ key: String) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, key as CFString, nil, 0)?.takeRetainedValue() as? Bool ?? false
    }
}

/// Reports the lid opening and closing.
@MainActor
final class LidMonitor {
    var onChange: ((Bool) -> Void)?
    private(set) var isClosed = LidMonitor.readClosed()
    private var port: IONotificationPortRef?
    private var notification: io_object_t = 0

    static func readClosed() -> Bool { LidSleepBlocker.rootDomainFlag("AppleClamshellState") }

    /// With an external display, a closed lid is a normal desk setup, not a Mac being carried.
    static var hasExternalDisplay: Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    func start() {
        guard port == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(service) }
        IOServiceAddInterestNotification(port, service, kIOGeneralInterest, { context, _, type, _ in
            // kIOPMMessageClamshellStateChange; the macro isn't visible to Swift.
            guard type == 0xE003_4100, let context else { return }
            let monitor = Unmanaged<LidMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.refresh() }
        }, Unmanaged.passUnretained(self).toOpaque(), &notification)
        refresh()
    }

    func stop() {
        if notification != 0 { IOObjectRelease(notification); notification = 0 }
        if let port { IONotificationPortDestroy(port) }
        port = nil
    }

    func refresh() {
        let closed = Self.readClosed()
        guard closed != isClosed else { return }
        isClosed = closed
        onChange?(closed)
    }
}

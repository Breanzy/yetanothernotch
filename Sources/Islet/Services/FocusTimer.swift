import AppKit
import SwiftUI

/// A Pomodoro-style countdown. One click starts the default length (1 hour unless changed).
@MainActor
final class FocusTimer: ObservableObject {
    enum Phase: Equatable {
        case idle
        case running(end: Date)
        case paused(remaining: TimeInterval)
        case finished
    }

    static let presets: [TimeInterval] = [5, 15, 25, 45, 60, 90].map { $0 * 60 }

    @Published private(set) var phase: Phase = .idle
    @Published var defaultLength: TimeInterval {
        didSet { UserDefaults.standard.set(defaultLength, forKey: "timer.default") }
    }

    private var completion: Timer?
    private var clearFinished: DispatchWorkItem?

    init() {
        let saved = UserDefaults.standard.double(forKey: "timer.default")
        defaultLength = saved > 0 ? saved : 60 * 60
    }

    var isActive: Bool {
        switch phase {
        case .running, .paused: true
        default: false
        }
    }

    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    func remaining(at date: Date = Date()) -> TimeInterval {
        switch phase {
        case .idle: defaultLength
        case .running(let end): max(0, end.timeIntervalSince(date))
        case .paused(let remaining): remaining
        case .finished: 0
        }
    }

    /// How often time-based views need to redraw: every second while counting down,
    /// otherwise practically never (state changes redraw them anyway).
    var tickInterval: TimeInterval { isRunning ? 1 : 3600 }

    // MARK: - Actions

    /// The quick button: start → pause → resume.
    func toggle() {
        switch phase {
        case .idle, .finished: start()
        case .running: pause()
        case .paused: resume()
        }
    }

    func start(_ length: TimeInterval? = nil) {
        run(until: Date().addingTimeInterval(length ?? defaultLength))
    }

    func pause() {
        guard case .running = phase else { return }
        completion?.invalidate()
        phase = .paused(remaining: remaining())
    }

    func resume() {
        guard case .paused(let remaining) = phase else { return }
        run(until: Date().addingTimeInterval(remaining))
    }

    /// The dial: changes the time left of the current session, or the length of the next one.
    func set(minutes: Double) {
        let length = minutes * 60
        switch phase {
        case .running: run(until: Date().addingTimeInterval(length))
        case .paused: phase = .paused(remaining: length)
        case .finished: reset(); defaultLength = length
        case .idle: defaultLength = length
        }
    }

    func reset() {
        completion?.invalidate()
        clearFinished?.cancel()
        phase = .idle
    }

    private func run(until end: Date) {
        completion?.invalidate()
        clearFinished?.cancel()
        phase = .running(end: end)
        let t = Timer(fire: end, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        RunLoop.main.add(t, forMode: .common)
        completion = t
    }

    private func finish() {
        phase = .finished
        NSSound(named: "Glass")?.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { NSSound(named: "Glass")?.play() }
        Haptics.tap()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { Haptics.tap() }
        // Show "Done" in the notch for a little while, then go back to idle.
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                if self?.phase == .finished { self?.reset() }
            }
        }
        clearFinished = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    // MARK: - Formatting

    static func format(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded(.up))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    static func label(for length: TimeInterval) -> String {
        let minutes = Int(length / 60)
        if minutes % 60 == 0 { return minutes == 60 ? "1 hour" : "\(minutes / 60) hours" }
        return minutes > 60 ? "\(minutes / 60) hr \(minutes % 60) min" : "\(minutes) min"
    }
}

// MARK: - Views

/// Home widget: a dial with the time left, like a kitchen timer. Drag around it to set the time
/// (one turn is an hour; keep turning for up to three), tap it or ▶︎ to start and pause.
struct TimerTile: View {
    @EnvironmentObject var timer: FocusTimer
    @EnvironmentObject var themes: ThemeStore
    @ViewState private var hovering = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(hovering ? 0.12 : 0.07))

            VStack(spacing: 6) {
                TimelineView(.periodic(from: .now, by: timer.tickInterval)) { ctx in
                    TimerDial(minutes: timer.remaining(at: ctx.date) / 60, color: ringColor) {
                        VStack(spacing: 1) {
                            Text(timeText(at: ctx.date))
                                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                                .foregroundStyle(timer.isRunning ? themes.accent : .white)
                            Text(statusText)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                    }
                }
                .onTapGesture { withAnimation(Animation.snappy.scaled) { timer.toggle() } }
                .help("Drag around the dial to set the time. Click to \(primaryHelp.lowercased())")

                HStack(spacing: 6) {
                    roundButton(timer.isRunning ? "pause.fill" : "play.fill", help: primaryHelp) {
                        withAnimation(Animation.snappy.scaled) { timer.toggle() }
                    }
                    if timer.isActive || timer.phase == .finished {
                        roundButton("arrow.counterclockwise", help: "Reset") {
                            withAnimation(Animation.snappy.scaled) { timer.reset() }
                        }
                    }
                }
            }
        }
        .hoverState($hovering)
    }

    private func roundButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            SymbolImage(symbol) // play ⇄ pause crossfades (see SymbolImage)
                .font(.system(size: 10, weight: .bold))
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var ringColor: Color {
        switch timer.phase {
        case .finished: .green
        case .paused: .white.opacity(0.5)
        default: themes.accent
        }
    }

    private var statusText: String {
        switch timer.phase {
        case .idle: "Focus"
        case .running: "Focusing"
        case .paused: "Paused"
        case .finished: "Done!"
        }
    }

    private var primaryHelp: String {
        switch timer.phase {
        case .idle, .finished: "Start a \(FocusTimer.label(for: timer.defaultLength)) focus timer"
        case .running: "Pause"
        case .paused: "Resume"
        }
    }

    private func timeText(at date: Date) -> String {
        switch timer.phase {
        case .idle: FocusTimer.format(timer.defaultLength)
        case .finished: "0:00"
        default: FocusTimer.format(timer.remaining(at: date))
        }
    }
}

/// The draggable ring. Hours already full show as a complete ring under the current lap.
struct TimerDial<Label: View>: View {
    @EnvironmentObject var timer: FocusTimer
    @EnvironmentObject var vm: NotchViewModel
    let minutes: Double
    let color: Color
    @ViewBuilder let label: Label

    static var size: CGFloat { 76 }
    private static var lineWidth: CGFloat { 6 }
    /// Unrounded minutes and last pointer position while dragging.
    @ViewState private var turned: Double?
    @ViewState private var lastPosition: Double?

    var body: some View {
        let turns = minutes / DialMath.minutesPerTurn
        let full = turns >= 1
        // A whole number of hours is a closed ring, not an empty one.
        let lap = turns > 0 && turns.truncatingRemainder(dividingBy: 1) == 0 ? 1 : turns.truncatingRemainder(dividingBy: 1)
        ZStack {
            Circle().stroke(full ? color.opacity(0.35) : .white.opacity(0.12), lineWidth: Self.lineWidth)
            Circle()
                .trim(from: 0, to: lap)
                .stroke(color, style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Circle()
                .fill(.white)
                .frame(width: 10, height: 10)
                .shadow(color: .black.opacity(0.4), radius: 1.5)
                .offset(y: -(Self.size - Self.lineWidth) / 2)
                .rotationEffect(.degrees(lap * 360))
            label
        }
        .padding(Self.lineWidth / 2)
        .frame(width: Self.size, height: Self.size)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { drag($0) }
                .onEnded { _ in turned = nil; lastPosition = nil }
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Timer length")
        .accessibilityValue(FocusTimer.label(for: (minutes.rounded(.up)) * 60))
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 5.0 : -5.0
            timer.set(minutes: min(DialMath.maxMinutes, max(1, minutes.rounded(.up) + step)))
        }
    }

    private func drag(_ value: DragGesture.Value) {
        vm.isTurningDial = true
        let center = Self.size / 2
        if turned == nil {
            turned = timer.phase == .finished ? 1 : max(1, timer.remaining() / 60)
            lastPosition = DialMath.position(x: value.startLocation.x, y: value.startLocation.y, center: center)
        }
        guard let now = DialMath.position(x: value.location.x, y: value.location.y, center: center) else { return }
        defer { lastPosition = now }
        guard let last = lastPosition, let before = turned else { return }
        let after = DialMath.advance(before, from: last, to: now)
        turned = after
        guard after.rounded() != before.rounded() else { return }
        timer.set(minutes: after.rounded())
        // A click every five minutes, like the notches on a real dial.
        if Int(after.rounded()) / 5 != Int(before.rounded()) / 5 { Haptics.tap() }
    }
}

/// Remaining time shown on the right side of the closed notch.
struct TimerCompactLabel: View {
    @EnvironmentObject var timer: FocusTimer
    @EnvironmentObject var themes: ThemeStore

    var body: some View {
        TimelineView(.periodic(from: .now, by: timer.tickInterval)) { ctx in
            Group {
                if timer.phase == .finished {
                    Label("Done", systemImage: "checkmark")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(.green)
                        .symbolEffect(.pulse)
                } else {
                    Text(FocusTimer.format(timer.remaining(at: ctx.date)))
                        .foregroundStyle(timer.isRunning ? themes.accent : .white.opacity(0.5))
                }
            }
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .lineLimit(1)
            .fixedSize()
        }
    }
}

import Foundation

/// The free streaming allowance: 15 minutes per local calendar day. Pro removes the cap
/// (see `StreamingUnlockStore`). Usage is kept on this device only.
@MainActor
final class DailyStreamingUsage: ObservableObject {
    static let dailyLimitSeconds: TimeInterval = 15 * 60
    /// Recheck while a session is live so the cap can end it mid-stream.
    private static let tickInterval: TimeInterval = 10

    private static let dayKey = "vamp.usage.day"
    private static let secondsKey = "vamp.usage.seconds"

    /// Seconds used today, including the live session when one is running. Observers end the session at the cap.
    @Published private(set) var secondsUsedToday: TimeInterval = 0

    private let defaults: UserDefaults
    private var storedSeconds: TimeInterval = 0
    private var sessionStart: Date?
    private var timer: Timer?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        rollOverIfNeeded()
        storedSeconds = defaults.double(forKey: Self.secondsKey)
        refresh()
    }

    deinit {
        timer?.invalidate()
    }

    var hasTimeRemaining: Bool { secondsUsedToday < Self.dailyLimitSeconds }

    func startSession() {
        guard sessionStart == nil else { return }
        rollOverIfNeeded()
        sessionStart = Date()
        timer = Timer.scheduledTimer(withTimeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        refresh()
    }

    func stopSession() {
        guard let start = sessionStart else { return }
        let now = Date()
        let effectiveStart = clampForMidnightRollover(now: now, sessionStart: start)
        storedSeconds += max(0, now.timeIntervalSince(effectiveStart))
        sessionStart = nil
        timer?.invalidate()
        timer = nil
        persist()
        refresh()
    }

    private func tick() {
        let now = Date()
        if let start = sessionStart {
            sessionStart = clampForMidnightRollover(now: now, sessionStart: start)
        } else {
            rollOverIfNeeded(now: now)
        }
        refresh(now: now)
        // Save the running total as the session goes. It used to be written only when the session
        // stopped, so force-quitting mid-stream refunded the minutes.
        defaults.set(secondsUsedToday, forKey: Self.secondsKey)
        defaults.set(Self.dayStamp(now), forKey: Self.dayKey)
    }

    private func refresh(now: Date = Date()) {
        let live = sessionStart.map { max(0, now.timeIntervalSince($0)) } ?? 0
        secondsUsedToday = storedSeconds + live
    }

    private func persist(now: Date = Date()) {
        defaults.set(storedSeconds, forKey: Self.secondsKey)
        defaults.set(Self.dayStamp(now), forKey: Self.dayKey)
    }

    /// If a live session crossed local midnight, reset yesterday's stored balance and only
    /// count the portion of the session elapsed since today's start-of-day.
    private func clampForMidnightRollover(now: Date, sessionStart: Date) -> Date {
        let today = Self.dayStamp(now)
        guard defaults.string(forKey: Self.dayKey) != today || Self.dayStamp(sessionStart) != today else {
            return sessionStart
        }
        storedSeconds = 0
        defaults.set(0, forKey: Self.secondsKey)
        defaults.set(today, forKey: Self.dayKey)
        let startOfToday = Calendar.current.startOfDay(for: now)
        return max(sessionStart, startOfToday)
    }

    /// The allowance resets at local midnight. A stored total from an earlier day is discarded.
    private func rollOverIfNeeded(now: Date = Date()) {
        let today = Self.dayStamp(now)
        guard defaults.string(forKey: Self.dayKey) != today else { return }
        storedSeconds = 0
        defaults.set(0, forKey: Self.secondsKey)
        defaults.set(today, forKey: Self.dayKey)
    }

    private static func dayStamp(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }
}

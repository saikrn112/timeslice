import SwiftUI
import TimesliceUI

/// A time label that ticks live by observing the shared TickClock. Isolating clock observation
/// here means only this small text re-renders at the tick rate — not the enclosing list/charts.
struct LiveTimeText: View {
    let clock: TickClock
    /// Committed base seconds (closed intervals). The live part is added when `isRunning`.
    let base: TimeInterval
    let isRunning: Bool
    /// Which live part. No default on purpose: `.session` on top of a closed total double-counts every
    /// block the session has rolled into, so each caller has to say what its base already includes.
    let live: Live
    enum Live { case session, today, unrecorded }
    let showMs: Bool
    var color: Color = .primary

    var body: some View {
        // Only a RUNNING row observes the clock. `@ObservedObject` here subscribed every instance,
        // so each of the ~78 rows in All Time was invalidated 10x/second by a clock that could only
        // change one of them — the list stuttered while scrolling for a task that wasn't moving.
        // A static row's text cannot change between ticks, so it must not depend on the clock at all.
        if isRunning {
            TickingTime(clock: clock, base: base, live: live, showMs: showMs, color: color)
        } else {
            label(base)
        }
    }

    private func label(_ seconds: TimeInterval) -> some View {
        Text(showMs ? Format.durationMs(seconds) : Format.duration(seconds))
            .monospacedDigit()
            .foregroundStyle(color)
    }

    /// The observing half, instantiated only for the one row that is actually ticking.
    private struct TickingTime: View {
        @ObservedObject var clock: TickClock
        let base: TimeInterval
        let live: Live
        let showMs: Bool
        let color: Color

        private var extra: TimeInterval {
            switch live {
            case .session: clock.elapsed
            case .today: clock.unrecordedToday
            case .unrecorded: clock.unrecorded
            }
        }

        var body: some View {
            Text(showMs ? Format.durationMs(base + extra) : Format.duration(base + extra))
                .monospacedDigit()
                .foregroundStyle(color)
        }
    }
}

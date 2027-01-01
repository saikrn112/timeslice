import Foundation

/// Applies timer taps that happened EARLIER than they arrived.
///
/// The web app on the phone has no database: with no connection it queues each tap with its time and
/// sends the queue when it is next opened online. By then the timer may have moved on here, so a tap
/// can't simply be obeyed as if it were happening now. The rule is the one every device already follows,
/// **the later start wins**:
///
///  • a tap ends whatever this device was timing at that moment, however long ago that was;
///  • a session that started AFTER the tap is newer, so it stands, and the tap's session ends where the
///    newer one begins.
///
/// Only this device's own rows are touched. Overlap with another device's rows is the merge's to settle
/// (`OverlapResolver`), and a timer running there right now is `TakeoverPolicy`'s.
public enum TimerReplay {

    /// Start `taskID` at `at`, or pause when `taskID` is nil.
    public struct Tap: Equatable, Sendable {
        public let taskID: Int64?
        public let at: Date

        public init(taskID: Int64?, at: Date) {
            self.taskID = taskID
            self.at = at
        }
    }

    public static func apply(_ tap: Tap, to store: IntervalStore, now: Date = Date()) throws {
        // A phone clock running ahead must not book time that hasn't happened.
        let at = min(tap.at, now)
        let open = try store.openInterval()
        let openSession = try store.openSessionStart()

        // Starting what is already running continues it, rather than cutting the session in two.
        if let taskID = tap.taskID, let open, open.projectID == taskID,
           let openSession, openSession <= at { return }

        try endSession(at: at, in: store, open: open, openSession: openSession, now: now)

        guard let taskID = tap.taskID else { return }
        let newer = try ownRows(from: at, in: store).filter { $0.sessionStart > at }
            .map(\.sessionStart).min()
        if let newer {
            // Under a second is a mis-tap corrected at once, not work.
            guard newer.timeIntervalSince(at) >= 1 else { return }
            try store.insertClosedInterval(projectID: taskID, start: at, end: newer)
        } else {
            try store.switchTo(projectID: taskID, at: at)
        }
    }

    /// End the session that was under way at `at`, trimming anything it recorded past that point.
    private static func endSession(at: Date, in store: IntervalStore, open: RunningInterval?,
                                   openSession: Date?, now: Date) throws {
        if let open, let openSession, openSession <= at {
            // The ordinary case, a tap that arrives as it happens: close the row where it stands.
            // Otherwise the session has rolled past the tap, and its later blocks are cut below.
            try store.stopOpenInterval(at: open.start <= at ? at : now)
        }
        for row in try ownRows(from: at, in: store)
        where row.sessionStart <= at && row.interval.end != nil {
            guard let end = row.interval.end, end > at else { continue }
            try store.deleteIntervalSlice(id: row.interval.id, from: at, to: end)
        }
    }

    /// This device's rows still going at `from` or starting after it, each with the start of the session
    /// it belongs to. A session is stored as back-to-back blocks, so a block's own start says nothing
    /// about which of two sessions is newer.
    private static func ownRows(from: Date, in store: IntervalStore) throws
        -> [(interval: Interval, sessionStart: Date)] {
        // Wide enough to walk back through a long session's blocks.
        let mine = try store.intervals(from: from.addingTimeInterval(-86_400))
            .filter { $0.deviceID == store.localDeviceID }
        let closed = OverlapResolver.sessionStarts(mine.filter { $0.end != nil })
        let openStart = try store.openSessionStart()
        return mine
            .filter { $0.end.map { $0 > from } ?? true }
            .map { ($0, ($0.end == nil ? openStart : closed[$0.id]) ?? $0.start) }
    }
}

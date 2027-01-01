import Foundation
import TimesliceCore

/// `NudgeScheduler` for a phone that can't schedule its own: the same two notifications, at the same moments,
/// in the same words, held here and pushed.
///
/// Like the installed app, there is no "still working?" one. See `NudgeScheduler.rearm` for why.
final class Nudges: @unchecked Sendable {
    struct Nudge: Codable, Equatable {
        let kind: String, title: String, body: String
        let due: Double
    }

    /// What arming depends on. Unchanged means a nudge that has already fired stays quiet, where any change
    /// (a switch, a pause, a new threshold) arms afresh, as `rearmNudges` does after each.
    struct Basis: Equatable {
        let runningSince: Date?, task: String?, pausedSince: Double?
        let config: [Int]
    }

    private let timer: WebTimer
    private let push: WebPush
    private let lock = NSLock()
    private var basis: Basis?
    private var pending: [Nudge] = []
    private var last: Nudge?

    init(timer: WebTimer, push: WebPush) {
        self.timer = timer
        self.push = push
    }

    /// What is waiting, and the last one sent if the timer hasn't changed since. iOS often doesn't tell the
    /// page that its notification was tapped (WebKit bug 268797), so the page asks for `last` on opening.
    var current: (armed: [Nudge], last: Nudge?) {
        lock.lock()
        defer { lock.unlock() }
        return (pending, last)
    }

    func start() {
        // Whatever fell due while the server was down or updating has been and gone.
        rearm()
        lock.lock()
        pending.removeAll { $0.due <= Date().timeIntervalSince1970 + 1 }
        lock.unlock()
        Thread.detachNewThread { [self] in
            while true {
                sleep(1)
                rearm()
                let now = Date().timeIntervalSince1970
                lock.lock()
                let due = pending.filter { $0.due <= now }
                pending.removeAll { $0.due <= now }
                last = due.last ?? last
                lock.unlock()
                for nudge in due {
                    if let message = try? JSONEncoder().encode(nudge) { push.send(message, topic: nudge.kind) }
                }
            }
        }
    }

    private func rearm() {
        guard let (now, nudges) = try? timer.nudges(unless: basis) else { return }
        lock.lock()
        defer { lock.unlock() }
        basis = now
        if let nudges { (pending, last) = (nudges, nil) }
    }
}

extension WebTimer {
    /// What should be armed for the timer as it stands, or nil when nothing it depends on has changed.
    func nudges(unless before: Nudges.Basis?, now: Date = Date()) throws -> (Nudges.Basis, [Nudges.Nudge]?) {
        try locked {
            let s = settings
            let since = try store.openSessionStart(), current = selected
            let basis = Nudges.Basis(runningSince: since, task: current.uid, pausedSince: current.pausedSince, config: [
                s.promptsEnabled, s.breakEveryMinutes, s.breakRestMinutes, s.idleNudgeMinutes])
            guard basis != before else { return (basis, nil) }
            var out: [Nudges.Nudge] = []
            let rest = BreakPolicy.Config(promptsEnabled: s.promptsEnabled == 1, everyMinutes: s.breakEveryMinutes,
                                          restMinutes: s.breakRestMinutes)
            if rest.enabled, since != nil {
                let worked = WorkRuns.workedSeconds(try store.intervals(from: now.addingTimeInterval(-86_400)),
                                                    gap: rest.restSeconds, perTask: false, since: nil, now: now)
                out.append(.init(kind: "break", title: "\(rest.everyMinutes)m without a break",
                                 body: "Pause for \(rest.restMinutes)m, or keep going?",
                                 due: now.timeIntervalSince1970 + BreakPolicy.delay(rest, workedSeconds: worked)))
            }
            let idle = NudgePolicy.Config(promptsEnabled: s.promptsEnabled == 1, sessionMinutes: s.autoPauseMinutes,
                                          pausedMinutes: s.idleNudgeMinutes)
            if let uid = current.uid, let paused = current.pausedSince,
               NudgePolicy.armsPausedNudge(idle, isPaused: since == nil, awaitingAnswer: false) {
                let name = try store.localID(table: "projects", uid: uid).flatMap { id in
                    try store.listProjects(includeArchived: true).first { $0.id == id }?.name
                }
                let delay = NudgePolicy.delay(since: Date(timeIntervalSince1970: paused), threshold: idle.pausedSeconds, now: now)
                out.append(.init(kind: "paused", title: "\(name ?? "Timeslice") is still paused",
                                 body: "Resume it if you're working — time isn't being recorded.",
                                 due: now.timeIntervalSince1970 + delay))
            }
            return (basis, out)
        }
    }
}

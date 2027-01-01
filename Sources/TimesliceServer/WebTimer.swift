import Foundation
import TimesliceCore

/// The timer behind the web app: what `TimerModel` is on the installed phone app.
///
/// Every total, order, colour and day boundary comes from Core. This class only applies taps and
/// describes the result, so the web app can't drift from the other devices.
///
/// All store access is under `lock`: requests arrive on their own threads and the sync loop has another,
/// while `IntervalStore` holds a single connection. Network work never happens while holding it.
final class WebTimer: @unchecked Sendable {
    static let deviceID = "iphone-cloud"

    let store: IntervalStore
    private let lock = NSRecursiveLock()
    private let stateURL: URL
    private var state: SavedState
    private var peers: [RunningMarker] = []
    private var peersObserved: [String: Date] = [:]
    private var lastClient = Date.distantPast
    var onChange: (@Sendable () -> Void)?

    /// What must survive a restart but isn't a synced fact.
    private struct SavedState: Codable {
        var currentTask: String?
        var pausedSince: Double?
        var takenOverBy: String?
        /// The phone's zone. Days split at the phone's midnight, and a server's own clock is often UTC.
        var timeZone: String?
        /// Taps already applied. The phone re-sends its queue when a reply is lost, and a start applied
        /// twice would be a second session.
        var applied: [String] = []
        /// A task "added" offline that turned out to exist already: the phone's id for it → the real one.
        var aliases: [String: String] = [:]
        /// What this device calls itself, when renamed in Settings.
        var label: String?
    }

    init(databaseURL: URL) throws {
        // Named rather than minted, and written where every other tool that opens this database looks.
        let directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.deviceID.write(to: directory.appendingPathComponent("device-id"), atomically: true, encoding: .utf8)
        store = try IntervalStore(databaseURL: databaseURL)
        try store.migrateIfNeeded()
        stateURL = databaseURL.deletingLastPathComponent().appendingPathComponent("web-state.json")
        state = (try? JSONDecoder().decode(SavedState.self, from: Data(contentsOf: stateURL))) ?? SavedState()
        try store.rememberDevice(id: Self.deviceID, label: label)
    }

    private var label: String { state.label ?? Self.deviceID }
    func rename(device name: String) throws {
        state.label = name.isEmpty ? nil : name
        try store.rememberDevice(id: Self.deviceID, label: label)
    }
    var selected: (uid: String?, pausedSince: Double?) { (state.currentTask, state.pausedSince) }
    func real(_ uid: String) -> String { state.aliases[uid] ?? uid }
    func alias(_ sent: String, to uid: String?) { if let uid { state.aliases[sent] = uid } }
    func deselect(_ sent: String?) {
        guard let sent, state.currentTask == real(sent) else { return }
        state.currentTask = nil
        state.pausedSince = nil
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func save() {
        try? JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    /// A threshold chosen on another device. Read from the synced row each time rather than through
    /// `AppSettings`, which belongs to the main actor and would seed values of its own: this device has no
    /// opinions to offer. The defaults are `AppSettings`' and only apply until the first sync.
    func setting<T: LosslessStringConvertible>(_ key: String, default fallback: T) -> T {
        ((try? store.settingValue(key)) ?? nil).flatMap { T($0.value) } ?? fallback
    }

    var calendar: Calendar { calendar(in: state.timeZone) }

    func calendar(in zone: String?) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = zone.flatMap(TimeZone.init(identifier:)) ?? .current
        c.firstWeekday = 1      // as the Macs have it; a container's locale has no opinion worth using
        return c
    }

    // MARK: - Taps

    struct Tap: Decodable {
        let id: String
        let type: String
        /// The phone's clock, in epoch seconds.
        let at: Double
        /// The task's uid, never a row id.
        var task: String?
        var name: String?
        /// A recorded block's uid, and the part of it to remove when the day shown cuts it.
        var interval: String?
        var from: Double?, to: Double?
        /// For the edits in `WebEdits`.
        var project: String?, tag: String?, note: String?, key: String?, value: String?
        var on: Bool?, seconds: Double?
    }

    struct Batch: Decodable {
        let taps: [Tap]
        /// The phone's clock as it sent this, to correct a clock that is wrong.
        let clientNow: Double
        var timeZone: String?
    }

    /// The phone says where it is on every request, so after a flight "today" is right before the first tap.
    func travel(to zone: String?) {
        locked {
            guard let zone, zone != state.timeZone, TimeZone(identifier: zone) != nil else { return }
            state.timeZone = zone
            save()
        }
    }

    func apply(_ batch: Batch, now: Date = Date()) throws {
        try locked {
            travel(to: batch.timeZone)
            // Under five seconds is ordinary network delay; correcting for it would only add jitter.
            let skew = now.timeIntervalSince1970 - batch.clientNow
            let correction = abs(skew) > 5 ? skew : 0
            defer { save() }
            for tap in batch.taps.sorted(by: { $0.at < $1.at }) where !state.applied.contains(tap.id) {
                try apply(tap, at: Date(timeIntervalSince1970: tap.at + correction), now: now)
                state.applied.append(tap.id)
            }
            state.applied = Array(state.applied.suffix(5000))
        }
        if !batch.taps.isEmpty { onChange?() }
    }

    private func apply(_ tap: Tap, at: Date, now: Date) throws {
        do {
            if try applyEdit(tap, at: at, now: now) { return }
        } catch {
            // Say a name already taken. Dropping it beats wedging every tap queued behind it.
            print("[timeslice] \(tap.type) not applied: \(error)")
            return
        }
        if tap.type == "add" { return try add(tap) }
        if tap.type == "deleteSession" {
            // As the installed app does it: a block the day cuts loses only the part shown, because taking
            // the rest would remove time from a day nobody was looking at. The running block is refused.
            guard let uid = tap.interval, let id = try store.localID(table: "intervals", uid: uid) else { return }
            if let from = tap.from, let to = tap.to {
                _ = try store.deleteIntervalSlice(id: id, from: Date(timeIntervalSince1970: from),
                                                  to: Date(timeIntervalSince1970: to))
            } else { _ = try store.deleteInterval(id: id) }
            return
        }
        if tap.type == "pause" || tap.type == "stop" {
            let before = try runningUID()
            try TimerReplay.apply(.init(taskID: nil, at: at), to: store, now: now)
            try noteTimer(before: before, at: min(at, now))
            // Stopping, unlike pausing, leaves no task selected. Unless a newer session kept running.
            if tap.type == "stop", try runningUID() == nil {
                state.currentTask = nil
                state.pausedSince = nil
            }
            state.takenOverBy = nil
            return
        }
        // An unknown task is one deleted on another device meanwhile. Ignoring it beats failing the whole
        // queue, which would wedge every later tap behind it.
        guard let sent = tap.task, let id = try store.localID(table: "projects", uid: real(sent))
        else { return }
        let before = try runningUID()
        switch tap.type {
        case "start":
            try TimerReplay.apply(.init(taskID: id, at: at), to: store, now: now)
        case "finish", "archive":
            if try store.openInterval()?.projectID == id {
                try TimerReplay.apply(.init(taskID: nil, at: at), to: store, now: now)
            }
            if tap.type == "finish" { try store.setProjectFinished(id: id, finished: true, at: at) }
            else { try store.setProjectArchived(id: id, archived: true) }
            deselect(sent)
            return
        case "unfinish": try store.setProjectFinished(id: id, finished: false)
        case "unarchive": try store.setProjectArchived(id: id, archived: false)
        case "rename":
            let name = (tap.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { try store.renameProject(id: id, name: String(name.prefix(200))) }
        default: break
        }
        try noteTimer(before: before, at: min(at, now))
    }

    /// Create a task under the uid the phone already gave it, so taps queued behind it still resolve.
    /// `/project` in the name files it, and a name that already exists is reused, as on the other apps.
    private func add(_ tap: Tap) throws {
        guard let uid = tap.task, UUID(uuidString: uid) != nil,
              try store.localID(table: "projects", uid: uid) == nil else { return }
        let parsed = TaskSearch.parse(String((tap.name ?? "").prefix(200)))
        let name = parsed.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        var group: Int64?
        if let token = parsed.groupToken, !token.isEmpty {
            group = try store.upsertTaskProject(
                name: token, colorHex: Palette.color(forIndex: try store.listTaskProjects().count))
        }
        let all = try store.listProjects(includeArchived: true)
        let color = Palette.color(forIndex: all.count)
        if try store.task(named: name, inGroup: group) != nil {
            let id = try store.createProject(name: name, colorHex: color, inGroup: group)
            state.aliases[uid] = try store.uid(table: "projects", id: id)
        } else {
            try store.insertRemoteTask(uid: uid, name: name, colorHex: color,
                                       sortOrder: (all.map(\.sortOrder).max() ?? -1) + 1,
                                       archived: false, finished: false, finishedAt: nil,
                                       taskProjectID: group, updatedAt: Date().timeIntervalSince1970)
        }
    }

    private func runningUID() throws -> String? {
        try store.openInterval().flatMap { try store.uid(table: "projects", id: $0.projectID) }
    }

    /// Keep "current" and "paused since" in step with what the store now says.
    private func noteTimer(before: String?, at: Date) throws {
        if let running = try runningUID() {
            state.currentTask = running
            state.pausedSince = nil
            state.takenOverBy = nil
        } else if let before {
            state.currentTask = before
            state.pausedSince = at.timeIntervalSince1970
        }
    }

    // MARK: - What the phone shows

    struct Snapshot: Encodable {
        struct Task: Encodable {
            let uid: String, name: String, color: String
            let project: String?
            let finished: Bool, archived: Bool
            /// Its project's uid, and its own colour, which only shows in Inbox.
            let projectID: String?, own: String
            /// Untouched long enough that Today hides it, and for how many days (-1 is never tracked).
            let quiet: Bool, quietDays: Int
            /// Finished before today, so off the phone's list altogether.
            let past: Bool
            let last: Double?
            /// Closed time only, in seconds. The running row's live time is added on the phone.
            let today: Double, total: Double
            /// "work" when another device is on it now.
            let elsewhere: String?
        }
        struct Running: Encodable {
            let task: String
            /// Where today's live time counts from: the open row's start, or midnight.
            let from: Double
            let since: Double
        }
        struct Sync: Encodable {
            let configured: Bool, signedIn: Bool
            let last: Double?
            let error: String?
        }
        struct Group: Encodable { let uid: String, name: String, color: String, tags: [String] }
        struct Label: Encodable { let uid: String, name: String, color: String }
        struct Device: Encodable { let id: String, label: String }
        let now: Double
        let version: String
        let device: String
        let dayStart: Double
        let running: Running?
        let current: String?
        let pausedSince: Double?
        let takenOverBy: String?
        let tasks: [Task], groups: [Group], tags: [Label], devices: [Device]
        let settings: Settings
        let palette: [String]
        let openNotes: Int
        let sync: Sync
    }

    func snapshot(sync: Snapshot.Sync, version: String, now: Date = Date()) throws -> Snapshot {
        try locked {
            lastClient = now
            let calendar = self.calendar
            let all = try store.listProjects(includeArchived: true)
            let groups = try store.listTaskProjects()
            let groupName = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.name) })
            let groupUID = try Dictionary(uniqueKeysWithValues: groups.map { ($0.id, try store.uid(table: "task_projects", id: $0.id) ?? "") })
            let tags = try store.listTags()
            let tagUID = try Dictionary(uniqueKeysWithValues: tags.map { ($0.id, try store.uid(table: "tags", id: $0.id) ?? "") })
            let intervals = try store.intervals()
            let closed = intervals.filter { !$0.isRunning }
            func seconds(_ totals: [ProjectTotal]) -> [Int64: Double] {
                Dictionary(uniqueKeysWithValues: totals.map { ($0.project.id, $0.seconds) })
            }
            let today = seconds(Aggregations.todayTotals(projects: all, intervals: closed, now: now,
                                                         calendar: calendar))
            let total = seconds(Aggregations.allTimeTotals(projects: all, intervals: closed, now: now))
            var activity = try store.lastActivityByProject()
            let quiet = Dormancy.dormantTaskIDs(lastActivity: activity, created: try store.projectCreationDates(),
                                                tasks: all, afterDays: setting("dormantAfterDays", default: 30), now: now,
                                                calendar: calendar)
            let elsewhere = LiveElsewhere.resolve(
                markers: peers, now: now, observedAt: peersObserved,
                localTaskID: { try? self.store.localID(table: "projects", uid: $0) }, intervals: intervals)
            if let elsewhere {
                activity[elsewhere.projectID] = max(activity[elsewhere.projectID] ?? elsewhere.since, elsewhere.since)
            }
            let labels = try store.deviceLabels()
            func label(_ id: String) -> String {
                labels[id].flatMap { $0.isEmpty ? nil : $0 } ?? TimeslicePaths.shortDeviceName(id)
            }

            let open = try store.openInterval()
            let current = try open?.projectID
                ?? state.currentTask.flatMap { try store.localID(table: "projects", uid: $0) }
            let ordered = TaskOrdering.recencyOrdered(display: all.filter { !$0.archived },
                                                      lastActivity: activity, current: current)
            let tasks = try (ordered + all.filter(\.archived)).compactMap { t -> Snapshot.Task? in
                guard let uid = try store.uid(table: "projects", id: t.id) else { return nil }
                return .init(uid: uid, name: t.name,
                             color: Palette.displayColorHex(for: t, groups: groups, allTasks: all),
                             project: t.taskProjectID.flatMap { groupName[$0] },
                             finished: t.finished, archived: t.archived,
                             projectID: t.taskProjectID.flatMap { groupUID[$0] }, own: t.colorHex,
                             quiet: quiet.contains(t.id),
                             quietDays: Dormancy.daysSince(activity[t.id], now: now, calendar: calendar) ?? -1,
                             past: !t.showsInToday(now: now, calendar: calendar),
                             last: activity[t.id]?.timeIntervalSince1970,
                             today: today[t.id] ?? 0, total: total[t.id] ?? 0,
                             elsewhere: elsewhere?.projectID == t.id ? elsewhere.map { label($0.deviceID) } : nil)
            }
            let dayStart = calendar.startOfDay(for: now)
            let running = try open.flatMap { o -> Snapshot.Running? in
                guard let uid = try store.uid(table: "projects", id: o.projectID) else { return nil }
                return .init(task: uid, from: max(o.start, dayStart).timeIntervalSince1970,
                             since: (try store.openSessionStart() ?? o.start).timeIntervalSince1970)
            }
            return Snapshot(now: now.timeIntervalSince1970, version: version, device: label(Self.deviceID),
                            dayStart: dayStart.timeIntervalSince1970, running: running,
                            current: try current.flatMap { try store.uid(table: "projects", id: $0) },
                            pausedSince: running == nil ? state.pausedSince : nil,
                            takenOverBy: running == nil ? state.takenOverBy.map(label) : nil,
                            tasks: tasks,
                            groups: try groups.map { g in
                                .init(uid: groupUID[g.id] ?? "", name: g.name, color: g.colorHex,
                                      tags: try store.tagIDs(for: .project(g.id)).compactMap { tagUID[$0] })
                            },
                            tags: tags.map { .init(uid: tagUID[$0.id] ?? "", name: $0.name, color: $0.colorHex) },
                            devices: labels.sorted { $0.key < $1.key }
                                .map { .init(id: $0.key, label: $0.value.isEmpty ? $0.key : $0.value) },
                            settings: settings, palette: Palette.colors,
                            openNotes: try store.listFeedback(includeResolved: false).count, sync: sync)
        }
    }

    // MARK: - For the sync loop

    /// Someone is looking, or the timer is running: worth polling as often as the other apps do.
    var isActive: Bool {
        locked { Date().timeIntervalSince(lastClient) < 60 || ((try? store.openInterval()) ?? nil) != nil }
    }

    func payload() throws -> SyncPayload {
        try locked {
            _ = try store.rollOpenInterval(chunkSeconds: TimeInterval(setting("deepBlockMinutes", default: 25) * 60))
            return try SyncEngine(store: store, deviceID: Self.deviceID, deviceLabel: label).buildPayload()
        }
    }

    func merge(_ remote: SyncPayload) throws {
        try locked {
            _ = try SyncEngine(store: store, deviceID: Self.deviceID).merge(remote)
        }
    }

    /// Record what the other devices are doing, and give up the timer if one of them started later.
    func settleTakeover(_ markers: [RunningMarker], observedAt: [String: Date], now: Date = Date()) throws {
        try locked {
            let intervals = try store.intervals(from: now.addingTimeInterval(-2 * 86_400))
            peers = TakeoverPolicy.sessionNormalized(markers, intervals: intervals) {
                try? self.store.localID(table: "projects", uid: $0)
            }
            peersObserved = observedAt
            let before = try runningUID()
            guard let decision = TakeoverPolicy.decide(localRunningSince: try store.openSessionStart(),
                                                       markers: peers, now: now, observedAt: observedAt)
            else { return }
            // Through the replay rule, not a bare stop: a session rolled into blocks after the takeover
            // has to lose those blocks too.
            try TimerReplay.apply(.init(taskID: nil, at: decision.pauseAt), to: store, now: now)
            try noteTimer(before: before, at: decision.pauseAt)
            state.takenOverBy = decision.byDeviceID
            save()
        }
    }

    func marker(now: Date = Date()) throws -> RunningMarker? {
        try locked {
            guard let uid = try runningUID(), let since = try store.openSessionStart() else { return nil }
            return RunningMarker(deviceID: Self.deviceID, taskUID: uid, since: since.timeIntervalSince1970,
                                 isRunning: true, writtenAt: now.timeIntervalSince1970)
        }
    }
}

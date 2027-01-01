import Foundation
import TimesliceCore

/// The Metrics page, assembled call for call as `MetricsScreen` does it on the installed phone app.
///
/// Every figure is Core's. What differs is only that a calendar is passed everywhere, because the phone's
/// midnight is not the server's.
struct WebMetrics: Encodable {
    struct Card: Encodable { let start: Double, end: Double, total: Double }
    struct Amount: Encodable { let name: String, color: String, seconds: Double }
    struct Capacity: Encodable {
        let total: Double, asked: Double
        let over: Bool
    }
    struct Budget: Encodable {
        let name: String, color: String
        /// "over", "behind", "onPace" or "met".
        let verdict: String
        let floor: Bool
        /// "day", "week", "month" or "once".
        let period: String
        let actual: Double, goal: Double, fraction: Double
        /// Where a floor should be by now, 0…1. A ceiling has no such point.
        let pace: Double?
        let rangeActual: Double, rangeGoal: Double, rangeFraction: Double
        let left: Double, over: Double
        let perDay: Double?
    }
    struct Block: Encodable {
        let name: String, color: String
        /// Hours into the day.
        let from: Double, to: Double
        let lane: Int
        /// Index into `devices`.
        let device: Int
    }
    struct Device: Encodable { let name: String, seconds: Double }
    struct Bar: Encodable { let start: Double, seconds: Double }
    struct Session: Encodable {
        let uid: String
        let name: String, color: String
        let device: String?
        let start: Double, end: Double
        let running: Bool
        /// The day cut it: the rest belongs to the day before or after.
        let clipped: Bool
    }

    let now: Double
    let unit: String
    let start: Double, end: Double
    let current: Bool
    /// The neighbouring periods to step to; absent at either edge.
    let previous: Double?, next: Double?
    let total: Double, deep: Double, focus: Double
    let deepMinutes: Int
    let switches: Int, longest: Double, perDay: Double, bestDay: Double, activeDays: Int
    let capacity: Capacity?
    let budgets: [Budget]
    let blocks: [Block]
    let devices: [Device]
    let bars: [Bar]
    /// Average seconds, Sunday first.
    let weekdays: [Double]
    let tasks: [Amount], projects: [Amount], tags: [Amount]
    let sessions: [Session]
    let sessionTotal: Int
    let strip: [Card]
}

extension WebTimer {
    func metrics(unit: RangeUnit, at: Double?, timeZone: String?, now: Date = Date()) throws -> WebMetrics {
        try locked {
            let calendar = timeZone.map { self.calendar(in: $0) } ?? self.calendar
            let earliest = try store.earliestIntervalStart()
            // Clamped, so a nonsense date can't ask for a strip of a million cards.
            let floor = min(earliest ?? now, now)
            let anchor = min(max(at.map(Date.init(timeIntervalSince1970:)) ?? now, floor), now)
            let range = DateRange.resolve(unit: unit, anchor: anchor, earliest: earliest, calendar: calendar)

            let all = try store.intervals()
            let tasks = try store.listProjects(includeArchived: true)
            let groups = try store.listTaskProjects()
            let tags = try store.listTags()
            let tagIDs = try store.effectiveTagIDsByTask()
            let labels = try store.deviceLabels()
            let deepMinutes = setting("deepBlockMinutes", default: 25)
            let focus = FocusRule(deepSeconds: Double(deepMinutes * 60),
                                  blendSeconds: Double(setting("microPauseSeconds", default: 60)))

            let taskByID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
            var colors: [Int64: String] = [:]
            func color(_ id: Int64) -> String {
                if let known = colors[id] { return known }
                let hex = taskByID[id].map { Palette.displayColorHex(for: $0, groups: groups, allTasks: tasks) }
                    ?? "#8E8E93"
                colors[id] = hex
                return hex
            }
            func name(_ id: Int64) -> String { taskByID[id]?.name ?? "(deleted task)" }
            func label(_ id: String?) -> String {
                guard let id else { return "unattributed" }
                return labels[id].flatMap { $0.isEmpty ? nil : $0 } ?? TimeslicePaths.shortDeviceName(id)
            }

            let isDay = unit == .day
            let summary = Aggregations.summary(intervals: all, range: range, focus: focus, now: now, calendar: calendar)
            let taskTotals = Aggregations.rangeTotals(projects: tasks, intervals: all, range: range, now: now)
            let targets = try store.listTargets(includeCompleted: true)

            let segments = isDay ? Aggregations.assignLanesByOverlap(
                Aggregations.daySegments(intervals: all, day: range.start, now: now, calendar: calendar)) : []
            let deviceIDs = Aggregations.orderedDevices(segments)

            // Newest first, and capped where the installed app caps it.
            let inRange = isDay ? all.filter { ($0.end ?? now) > range.start && $0.start < range.end } : []
            let sessions = try inRange.sorted { $0.start > $1.start }.prefix(40).compactMap { i -> WebMetrics.Session? in
                guard let uid = try store.uid(table: "intervals", id: i.id) else { return nil }
                let rawEnd = i.end ?? now
                let start = max(i.start, range.start), end = min(rawEnd, range.end)
                return .init(uid: uid, name: name(i.projectID), color: color(i.projectID),
                             device: labels.count > 1 ? i.deviceID.map(label) : nil,
                             start: start.timeIntervalSince1970, end: end.timeIntervalSince1970,
                             running: i.isRunning && end == rawEnd,
                             clipped: start > i.start || end < rawEnd)
            }

            func amounts(_ rows: [WebMetrics.Amount]) -> [WebMetrics.Amount] {
                rows.filter { $0.seconds > 0 }.sorted { $0.seconds > $1.seconds }
            }
            let previous = range.stepped(by: -1, earliest: earliest, calendar: calendar)
            let next = range.stepped(by: 1, earliest: earliest, calendar: calendar)

            return WebMetrics(
                now: now.timeIntervalSince1970, unit: unit.rawValue,
                start: range.start.timeIntervalSince1970, end: range.end.timeIntervalSince1970,
                current: range.contains(now),
                previous: previous != range && previous.end > floor ? previous.start.timeIntervalSince1970 : nil,
                next: next != range && next.start <= now ? next.start.timeIntervalSince1970 : nil,
                total: summary.totalSeconds, deep: summary.deepSeconds, focus: summary.focusRatio,
                deepMinutes: deepMinutes, switches: summary.switches, longest: summary.longestSessionSeconds,
                perDay: summary.avgPerActiveDay, bestDay: summary.bestDaySeconds, activeDays: summary.activeDays,
                capacity: isDay ? capacity(targets: targets, range: range, tasks: tasks, tagIDs: tagIDs, calendar: calendar) : nil,
                budgets: BudgetRows.build(targets: targets, tasks: tasks, groups: groups, tags: tags, tagIDsByTask: tagIDs,
                                          intervals: all, viewedRange: range, now: now,
                                          calendar: calendar).map(Self.budget),
                blocks: segments.map { s in
                    .init(name: name(s.projectID), color: color(s.projectID), from: s.startHour, to: s.endHour,
                          lane: s.lane, device: deviceIDs.firstIndex(of: s.deviceID) ?? 0)
                },
                devices: deviceIDs.map { id in
                    .init(name: label(id), seconds: segments.filter { $0.deviceID == id }
                        .reduce(0) { $0 + ($1.endHour - $1.startHour) * 3600 })
                },
                bars: isDay ? [] : Aggregations.buckets(intervals: all, range: range, focus: focus, now: now, calendar: calendar)
                    .map { .init(start: $0.start.timeIntervalSince1970, seconds: $0.totalSeconds) },
                weekdays: isDay ? [] : Aggregations.weekdayAverages(intervals: all, range: range, now: now, calendar: calendar)
                    .map(\.averageSeconds),
                tasks: amounts(taskTotals.map { .init(name: $0.project.name, color: color($0.project.id), seconds: $0.seconds) }),
                projects: amounts(Aggregations.rollUp(totals: taskTotals, taskProjects: groups).map {
                    .init(name: $0.project?.name ?? "Inbox", color: $0.project?.colorHex ?? "#8E8E93", seconds: $0.seconds)
                }),
                tags: amounts(Aggregations.tagTotals(tags: tags, intervals: all, tagIDsByTask: tagIDs, range: range, now: now)
                    .map { .init(name: $0.name, color: $0.colorHex, seconds: $0.seconds) }),
                sessions: Array(sessions), sessionTotal: inRange.count,
                strip: strip(range, all, focus: focus, earliest: earliest, now: now, calendar: calendar))
        }
    }

    private static func budget(_ row: BudgetRows.Row) -> WebMetrics.Budget {
        let p = row.progress, floor = p.target.direction == .atLeast
        return .init(name: p.name, color: row.colorHex, verdict: "\(p.verdict)", floor: floor,
                     period: "\(p.target.period)", actual: p.actualSeconds, goal: p.target.seconds,
                     fraction: p.percent / 100, pace: floor ? p.elapsedFraction : nil,
                     rangeActual: p.rangeSeconds, rangeGoal: p.rangeExpectedSeconds, rangeFraction: p.rangePercent / 100,
                     left: p.remainingSeconds, over: p.overSeconds, perDay: p.requiredPerDaySeconds)
    }

    /// What the plan asks of the viewed day's waking hours, from the same solver as the Planner page.
    private func capacity(targets: [Target], range: DateRange, tasks: [Project], tagIDs: [Int64: Set<Int64>],
                          calendar: Calendar) -> WebMetrics.Capacity? {
        guard !targets.isEmpty else { return nil }
        let plan = Planner.plan(.init(
            targets: targets, reservations: (try? store.listReservations()) ?? [], membership: SubjectMembership(tasks: tasks, tagIDsByTask: tagIDs),
            names: [:], wakingSecondsPerDay: setting("wakingHours", default: 16.0) * 3600))
        let weekday = calendar.component(.weekday, from: range.start)
        return plan.days.first { $0.weekday == weekday }.map {
            .init(total: $0.capacitySeconds, asked: $0.reservedSeconds + $0.committedSeconds, over: $0.isOverCapacity)
        }
    }

    /// This period and up to 60 before it, further if the selection is older. Oldest first.
    private func strip(_ range: DateRange, _ all: [Interval], focus: FocusRule, earliest: Date?, now: Date,
                       calendar: Calendar) -> [WebMetrics.Card] {
        guard range.unit != .all else { return [] }
        var windows: [DateRange] = []
        var cursor = DateRange.resolve(unit: range.unit, anchor: now, earliest: earliest, calendar: calendar)
        while windows.count < 4000 {
            windows.append(cursor)
            if windows.count >= 60, cursor.start <= range.start { break }
            if let earliest, cursor.start <= earliest { break }
            let next = cursor.stepped(by: -1, earliest: earliest, calendar: calendar)
            guard next.start < cursor.start else { break }
            cursor = next
        }
        windows.reverse()
        let inSpan = all.filter { ($0.end ?? now) >= windows[0].start }
        return zip(windows, Aggregations.windowTotals(intervals: inSpan, windows: windows, focus: focus, now: now,
                                                      calendar: calendar)).map {
            .init(start: $0.start.timeIntervalSince1970, end: $0.end.timeIntervalSince1970, total: $1.total)
        }
    }
}

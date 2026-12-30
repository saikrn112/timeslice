import Foundation
import TimesliceCore

/// Cuts a span out of one recorded interval, through the store's own `deleteIntervalSlice`.
///
/// Corrections like "that 40 minutes was really 20" come up regularly, and until now they were done
/// either by hand in the UI or with raw SQL. Raw SQL is the wrong tool: an interval is a synced fact
/// keyed by a uid, so a correction has to tombstone the original and re-insert the surviving pieces
/// under fresh uids, or the old row simply comes back from another device on the next merge. That logic
/// already exists and is tested — this only reaches it from a shell.
///
///     swift run TimesliceTrim --db <path> --id 2353 --from "2026-09-27 07:10:50" --to "2026-09-27 07:31:41"
///     swift run TimesliceTrim --db <path> --id 2353 --keep-minutes 20
///     swift run TimesliceTrim --db <path> --add 248 --from "2026-12-29 19:48:04" --to "2026-12-29 20:52:46"
///
/// `--keep-minutes` is the common case: keep the first N minutes of the interval and cut the rest.
/// Prints the row before and after, and refuses a running interval (its end moves with the clock, so
/// the span being cut wouldn't be the span you asked for).

func value(for flag: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: flag),
          i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}

let formatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func describe(_ i: Interval, _ name: String) -> String {
    let end = i.end.map { formatter.string(from: $0) } ?? "running"
    let mins = (i.end ?? Date()).timeIntervalSince(i.start) / 60
    return String(format: "  [%d] %@  %@ → %@  %.1fm  %@",
                  i.id, name, formatter.string(from: i.start), end, mins, i.deviceID ?? "-")
}

/// `--overlaps` reports (and with `--apply`, removes) every double-counted span in the database.
/// `--auto` selects exactly what `SyncEngine.merge` settles unattended, so running it here is the same as
/// waiting for the next sync — and a dry run shows what the next sync is about to do.
func autoResolvable(_ clip: OverlapResolver.Clip, _ rows: [Interval]) -> Bool {
    clip.removedSeconds <= SyncEngine.autoResolveOverlapSeconds
        || OverlapResolver.isTakeoverRace(clip, intervals: rows)
}

func reportOverlaps(dbPath: String, apply: Bool, limitMinutes: Double?) throws {
    let auto = CommandLine.arguments.contains("--auto")
    let store = try IntervalStore(databaseURL: URL(fileURLWithPath: dbPath))
    try store.migrateIfNeeded()
    let names = Dictionary(uniqueKeysWithValues: try store.listProjects(includeArchived: true)
        .map { ($0.id, $0.name) })
    let all = try store.intervals()
    var uids: [Int64: String] = [:]
    for (interval, uid) in try store.intervalsWithUIDs() { uids[interval.id] = uid }
    let limit = (limitMinutes ?? .infinity) * 60
    let clips = OverlapResolver.clips(all, uids: uids)
        .filter { $0.removedSeconds <= limit && (!auto || autoResolvable($0, all)) }
    let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    guard !clips.isEmpty else { print("no overlap"); return }

    var removed: TimeInterval = 0
    for clip in clips {
        removed += clip.removedSeconds
        let name = names[clip.projectID] ?? "?"
        let lost = clip.lostTo.compactMap { id -> String? in
            guard let o = byID[id] else { return nil }
            return "\(names[o.projectID] ?? "?")@\(o.deviceID ?? "-")"
        }.joined(separator: ", ")
        print(String(format: "%@  %@ → %@  %@", formatter.string(from: clip.originalStart),
                     name, clip.deviceID ?? "-", "overlaps \(lost)"))
        print(String(format: "    -%.1fm, keeping %@", clip.removedSeconds / 60,
                     clip.keep.isEmpty
                        ? "nothing (covered entirely)"
                        : clip.keep.map {
                            "\(formatter.string(from: $0.start).suffix(8))–\(formatter.string(from: $0.end).suffix(8))"
                          }.joined(separator: " + ")))
    }
    print(String(format: "\n%d interval(s), %.1f minutes double-counted", clips.count, removed / 60))
    guard apply else { print("dry run — pass --apply to write"); return }
    let applied = try store.resolveClosedOverlaps { clip, rows in
        clip.removedSeconds <= limit && (!auto || autoResolvable(clip, rows))
    }
    print("applied to \(applied.count) interval(s)")
    print("remaining overlap: \(OverlapResolver.clips(try store.intervals()).count)")
}

do {
    // `--merge FROM --into TO` folds a duplicate task into its keeper. Dry run by default, like the rest.
    if let fromRaw = value(for: "--merge"), let from = Int64(fromRaw),
       let toRaw = value(for: "--into"), let to = Int64(toRaw) {
        guard let dbPath = value(for: "--db") else { print("need --db"); exit(2) }
        let store = try IntervalStore(databaseURL: URL(fileURLWithPath: dbPath))
        try store.migrateIfNeeded()
        let tasks = try store.listProjects(includeArchived: true)
        guard let a = tasks.first(where: { $0.id == from }), let b = tasks.first(where: { $0.id == to }) else {
            print("no such task"); exit(1)
        }
        let moving = try store.intervals().filter { $0.projectID == from }
        let mins = moving.reduce(0.0) { $0 + (($1.end ?? Date()).timeIntervalSince($1.start)) } / 60
        print(String(format: "merge [%d] %@ (%d intervals, %.1fm) into [%d] %@",
                     from, a.name, moving.count, mins, to, b.name))
        guard CommandLine.arguments.contains("--apply") else { print("dry run — pass --apply to write"); exit(0) }
        let moved = try store.mergeTask(id: from, into: to)
        print("moved \(moved) interval(s); [\(from)] deleted")
        exit(0)
    }
    // `--add TASK --from --to` records a block you forgot to time ("I was on X from 7:48 to 8:53").
    // Refuses any overlap, so it can never double-count. The row is stamped with THIS Mac's device id,
    // read from the live data folder rather than beside `--db`: a rehearsal copy has no device-id file,
    // and the id derived in its place made the block show up as a fourth device. `--to now` is allowed.
    if let taskRaw = value(for: "--add"), let task = Int64(taskRaw) {
        guard let dbPath = value(for: "--db") else { print("need --db"); exit(2) }
        let store = try IntervalStore(databaseURL: URL(fileURLWithPath: dbPath))
        try store.migrateIfNeeded()
        guard let name = try store.listProjects(includeArchived: true).first(where: { $0.id == task })?.name
        else { print("no task \(task)"); exit(1) }
        guard let from = value(for: "--from").flatMap(formatter.date(from:)),
              let to = value(for: "--to") == "now" ? Date() : value(for: "--to").flatMap(formatter.date(from:)),
              from < to else { print("need --from \"y-M-d H:m:s\" --to \"y-M-d H:m:s\"|now"); exit(2) }
        let clash = try store.intervals(from: from, to: to).filter { ($0.end ?? Date()) > from && $0.start < to }
        let names = Dictionary(uniqueKeysWithValues: try store.listProjects(includeArchived: true).map { ($0.id, $0.name) })
        guard clash.isEmpty else {
            print("refused: overlaps"); clash.forEach { print(describe($0, names[$0.projectID] ?? "?")) }; exit(1)
        }
        let device = value(for: "--device") ?? TimeslicePaths.deviceID()
        print(String(format: "add [%d] %@  %@ → %@  %.1fm  %@", task, name, formatter.string(from: from),
                     formatter.string(from: to), to.timeIntervalSince(from) / 60, device))
        guard CommandLine.arguments.contains("--apply") else { print("dry run — pass --apply to write"); exit(0) }
        try store.insertClosedInterval(projectID: task, start: from, end: to, deviceID: device)
        print("added")
        exit(0)
    }
    if CommandLine.arguments.contains("--overlaps") {
        guard let dbPath = value(for: "--db") else { print("need --db"); exit(2) }
        try reportOverlaps(dbPath: dbPath, apply: CommandLine.arguments.contains("--apply"),
                           limitMinutes: value(for: "--max-minutes").flatMap(Double.init))
        exit(0)
    }
    guard let dbPath = value(for: "--db"), let idRaw = value(for: "--id"), let id = Int64(idRaw) else {
        print("usage: TimesliceTrim --db <path> --id <interval id> "
              + "[--keep-minutes N | --from \"y-M-d H:m:s\" --to \"y-M-d H:m:s\"] [--apply]")
        exit(2)
    }
    let store = try IntervalStore(databaseURL: URL(fileURLWithPath: dbPath))
    try store.migrateIfNeeded()
    let names = Dictionary(uniqueKeysWithValues: try store.listProjects(includeArchived: true)
        .map { ($0.id, $0.name) })
    guard let target = try store.intervals().first(where: { $0.id == id }) else {
        print("no interval \(id)"); exit(1)
    }
    print("before:"); print(describe(target, names[target.projectID] ?? "?"))
    guard let end = target.end else { print("refused: interval is running"); exit(1) }

    let from: Date
    let to: Date
    if let keep = value(for: "--keep-minutes").flatMap(Double.init) {
        from = target.start.addingTimeInterval(keep * 60)
        to = end
    } else if let f = value(for: "--from").flatMap(formatter.date(from:)),
              let t = value(for: "--to").flatMap(formatter.date(from:)) {
        from = f; to = t
    } else {
        print("need --keep-minutes or --from/--to"); exit(2)
    }
    print(String(format: "cutting %@ → %@ (%.1fm)", formatter.string(from: from),
                 formatter.string(from: to), to.timeIntervalSince(from) / 60))

    // Dry run by default. A correction is a write to real data, so it takes an explicit --apply.
    guard CommandLine.arguments.contains("--apply") else {
        print("dry run — pass --apply to write"); exit(0)
    }
    let pieces = try store.deleteIntervalSlice(id: id, from: from, to: to)
    guard pieces >= 0 else { print("refused by the store"); exit(1) }
    print("after: \(pieces) piece(s) kept")
    for i in try store.intervals() where i.projectID == target.projectID
        && i.start >= target.start.addingTimeInterval(-1) && i.start <= end {
        print(describe(i, names[i.projectID] ?? "?"))
    }
} catch {
    print("failed: \(error)")
    exit(1)
}

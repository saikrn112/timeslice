import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

// SQLite wants to know whether a bound text/blob is transient (copy it) or static.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// The append-only interval store. Everything is intervals + projects; all aggregation
/// happens in `Aggregations` over the rows this store returns. Holds one connection for
/// its lifetime so transactions and WAL work cleanly (single-user, single-process app).
public final class IntervalStore {
    private let databaseURL: URL

    /// Beside the database and named AFTER it, so two databases sharing a folder don't share
    /// images — which they did when this was a plain "attachments" sibling, and a second store
    /// then saw the first one's files as its own.
    public var attachmentsDirectory: URL {
        let stem = databaseURL.deletingPathExtension().lastPathComponent
        let dir = databaseURL.deletingLastPathComponent()
            .appendingPathComponent("\(stem)-attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var db: OpaquePointer?

    public init(databaseURL: URL = TimeslicePaths.defaultDatabaseURL()) throws {
        self.databaseURL = databaseURL
        // Self-stamp so every entry point (app, replay harness, tools) attributes what it writes
        // without each having to remember to set it. Same derivation sync uses, so the ids agree.
        self.localDeviceID = TimeslicePaths.deviceID(databaseURL: databaseURL)
        try open()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    public var resolvedDatabaseURL: URL { databaseURL }

    /// Stamped onto every interval this device records, so the timeline and session list can say
    /// which machine the time came from. Set once at startup; nil in tests/tools, which leaves
    /// `device_id` NULL (shown as unattributed rather than mis-attributed).
    public var localDeviceID: String?

    // MARK: - Connection

    private func open() throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if sqlite3_open(databaseURL.path, &db) != SQLITE_OK {
            throw lastError()
        }
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA foreign_keys=ON")
    }

    // MARK: - Migration

    public func migrateIfNeeded() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS projects (
            id         INTEGER PRIMARY KEY AUTOINCREMENT,
            name       TEXT NOT NULL,
            color_hex  TEXT NOT NULL DEFAULT '#8E8E93',
            sort_order INTEGER NOT NULL DEFAULT 0,
            archived   INTEGER NOT NULL DEFAULT 0,
            created_at TEXT DEFAULT (datetime('now'))
        );

        CREATE TABLE IF NOT EXISTS intervals (
            id         INTEGER PRIMARY KEY AUTOINCREMENT,
            project_id INTEGER NOT NULL REFERENCES projects(id),
            start_utc  REAL NOT NULL,
            end_utc    REAL,
            running    INTEGER NOT NULL DEFAULT 0,
            created_at TEXT DEFAULT (datetime('now'))
        );
        CREATE INDEX IF NOT EXISTS idx_intervals_project ON intervals(project_id);
        CREATE INDEX IF NOT EXISTS idx_intervals_start   ON intervals(start_utc);

        -- Enforce "at most one running interval" at the DB level. A partial unique index on
        -- (end_utc IS NULL) would NOT work: SQLite treats NULLs as distinct. The explicit
        -- running flag makes the constraint real.
        CREATE UNIQUE INDEX IF NOT EXISTS idx_one_running ON intervals(running) WHERE running = 1;
        """)

        // Migration: `finished` flag (distinct from `archived`). Finished tasks still count in
        // Today/All-Time but render struck-through at the end of the list; archived tasks leave
        // those views entirely. Ignore the error if the column already exists.
        _ = sqlite3_exec(db, "ALTER TABLE projects ADD COLUMN finished INTEGER NOT NULL DEFAULT 0", nil, nil, nil)
        // When a task was marked done (epoch seconds). Lets a finished task stay visible+struck
        // through for the rest of that day, then drop out of Today while remaining in All Time.
        _ = sqlite3_exec(db, "ALTER TABLE projects ADD COLUMN finished_at REAL", nil, nil, nil)

        // Grouping: one optional project per task. NOTE the naming — the `projects` table above
        // holds TASKS (early name, never migrated), so the grouping table is `task_projects`.
        //
        // Only tasks carry the reference; intervals are untouched. That's what makes
        // re-categorising retroactive for free: the interval still points at its task, the task
        // points at a different group, and every rollup recomputes with no data migration.
        _ = sqlite3_exec(db, """
        CREATE TABLE IF NOT EXISTS task_projects (
            id         INTEGER PRIMARY KEY AUTOINCREMENT,
            name       TEXT NOT NULL UNIQUE,
            color_hex  TEXT NOT NULL DEFAULT '#8E8E93',
            sort_order INTEGER NOT NULL DEFAULT 0,
            created_at TEXT DEFAULT (datetime('now'))
        );
        """, nil, nil, nil)
        // NULL = Inbox. Inbox is implicit — never a row — so there's nothing to keep in sync.
        _ = sqlite3_exec(db, "ALTER TABLE projects ADD COLUMN task_project_id INTEGER REFERENCES task_projects(id)", nil, nil, nil)
        _ = sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_projects_task_project ON projects(task_project_id)", nil, nil, nil)

        // MARK: Sync groundwork (no networking; these just make the store merge-safe)
        //
        // `uid` is a SEPARATE sync identity, not a replacement for `id`. Local `id` stays an
        // INTEGER PRIMARY KEY so nothing in Interval/DaySegment/Identifiable has to change;
        // AUTOINCREMENT ids are only unique *per device*, so a merge keys on `uid` instead.
        for table in ["intervals", "projects", "task_projects"] {
            _ = sqlite3_exec(db, "ALTER TABLE \(table) ADD COLUMN uid TEXT", nil, nil, nil)
            _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_\(table)_uid ON \(table)(uid)", nil, nil, nil)
        }

        // Which device recorded an interval. Needed so the timeline/sessions can attribute a block
        // to a machine; NULL means "recorded before this column existed" (or by an older build),
        // which the UI shows as unattributed rather than guessing.
        _ = sqlite3_exec(db, "ALTER TABLE intervals ADD COLUMN device_id TEXT", nil, nil, nil)

        // Last-write-wins needs a mutation timestamp. `created_at` can't serve: it never changes,
        // so two devices renaming the same task would have no way to order the edits.
        for table in ["projects", "task_projects"] {
            _ = sqlite3_exec(db, "ALTER TABLE \(table) ADD COLUMN updated_at REAL", nil, nil, nil)
        }

        // Device labels have to persist independently of live presence: an interval recorded months
        // ago by a machine that is currently offline still needs a name in the timeline. The peer
        // list only knows devices that published recently, so it can't answer that.
        _ = sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS devices (device_id TEXT PRIMARY KEY, label TEXT, last_seen REAL)", nil, nil, nil)

        // Deletes must leave a trace. `deleteProject`/`resetProjectIntervals` issue real DELETEs,
        // so without tombstones the other device's log would re-add the rows and a delete would
        // appear not to work.
        _ = sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS tombstones (uid TEXT PRIMARY KEY, kind TEXT NOT NULL, deleted_at REAL NOT NULL)", nil, nil, nil)

        // The `UNIQUE` on task_projects.name is case-SENSITIVE, but `taskProject(named:)` looks up
        // with COLLATE NOCASE. That mismatch lets "personal" and "Personal" coexist while lookups
        // arbitrarily pick one — and a merge would create exactly that pair. A case-insensitive
        // index makes the constraint match the lookup.
        _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_task_projects_name_nocase ON task_projects(name COLLATE NOCASE)", nil, nil, nil)

        // MARK: Tags and targets
        //
        // A tag is a flat label attached to a PROJECT or an individual TASK; a task inherits its
        // project's tags. Deliberately not a third level in the hierarchy — tags overlap freely and
        // don't have to cover everything, so nothing new has to be filled in when creating a task.
        //
        // `subject_kind` + `subject_id` rather than two nullable columns: one link row shape, and
        // adding a future subject type doesn't change the schema.
        _ = sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS tags (
                id         INTEGER PRIMARY KEY AUTOINCREMENT,
                name       TEXT NOT NULL,
                color_hex  TEXT NOT NULL DEFAULT '#8E8E93',
                sort_order INTEGER NOT NULL DEFAULT 0,
                uid        TEXT,
                updated_at REAL,
                created_at TEXT DEFAULT (datetime('now'))
            )
            """, nil, nil, nil)
        // Case-insensitive uniqueness, matching how task_projects learned it the hard way: a
        // case-SENSITIVE constraint lets "Office" and "office" coexist while lookups pick one
        // arbitrarily, and a merge would create exactly that pair.
        _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_tags_name_nocase ON tags(name COLLATE NOCASE)", nil, nil, nil)
        _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_tags_uid ON tags(uid)", nil, nil, nil)

        _ = sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS tag_links (
                id           INTEGER PRIMARY KEY AUTOINCREMENT,
                tag_id       INTEGER NOT NULL REFERENCES tags(id),
                subject_kind TEXT NOT NULL,          -- 'task' | 'project'
                subject_id   INTEGER NOT NULL,
                uid          TEXT,
                updated_at   REAL
            )
            """, nil, nil, nil)
        // One link per (tag, subject) — re-tagging must be idempotent rather than piling up rows.
        _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_tag_links_unique ON tag_links(tag_id, subject_kind, subject_id)", nil, nil, nil)
        _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_tag_links_uid ON tag_links(uid)", nil, nil, nil)
        _ = sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_tag_links_subject ON tag_links(subject_kind, subject_id)", nil, nil, nil)

        // A target can point at a task, a project OR a tag, so a per-project budget needs no tag
        // and a cross-project one needs no restructuring.
        _ = sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS targets (
                id           INTEGER PRIMARY KEY AUTOINCREMENT,
                subject_kind TEXT NOT NULL,          -- 'task' | 'project' | 'tag'
                subject_id   INTEGER NOT NULL,
                seconds      REAL NOT NULL,
                direction    TEXT NOT NULL,          -- 'atLeast' | 'atMost'
                period       TEXT NOT NULL,          -- 'day' | 'week' | 'month'
                uid          TEXT,
                updated_at   REAL
            )
            """, nil, nil, nil)
        // Manual ordering for the allocations list. Backfilled from rowid so existing rows keep the
        // order they already appeared in rather than jumping around on first launch.
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN sort_order INTEGER", nil, nil, nil)
        // Which weekdays the allocation is meant to be worked on (bitmask, Sunday = bit 0). NULL on
        // rows that predate it, read as every day — the behaviour they already had.
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN weekdays INTEGER", nil, nil, nil)
        // How the total wants to be spread — see `TargetShape`. Three columns rather than a blob so
        // SQL stays readable and an older build simply ignores what it doesn't know. NULL reads as
        // flexible, which is what every allocation was before shapes existed.
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN shape_kind INTEGER", nil, nil, nil)
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN shape_min REAL", nil, nil, nil)
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN shape_count INTEGER", nil, nil, nil)
        // When an allocation applies: the first and last day, inclusive, or NULL for unbounded.
        //
        // NULL is load-bearing and means "no bound", never "cleared" — an older peer that has never heard of
        // these columns must not be able to delete a window by omitting it. Distinct from `created_at` and
        // `completed_at`, which record when the row was written and retired rather than when it takes effect.
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN starts_on REAL", nil, nil, nil)
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN ends_on REAL", nil, nil, nil)
        // Every how many periods: NULL or 1 means every one, which is what every allocation was before.
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN interval_count INTEGER", nil, nil, nil)
        // Chosen days, comma-separated epoch seconds at local start-of-day. A list rather than its own table
        // because it is read and written whole, always with its allocation, and never queried across rows.
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN chosen_dates TEXT", nil, nil, nil)

        // Non-negotiables: hours claimed before any allocation gets a look in.
        //
        // Declared, not derived. Tracked time averages about five hours of a sixteen-hour day, so the
        // rest — meals, commute, getting ready — never becomes a row here and cannot be inferred. A
        // planner that read "free time" off history would believe a Tuesday has ten hours spare when
        // its allocations already ask for fourteen.
        _ = sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS reservations (
                id              INTEGER PRIMARY KEY AUTOINCREMENT,
                name            TEXT NOT NULL,
                weekdays        INTEGER NOT NULL DEFAULT 127,
                seconds_per_day REAL NOT NULL,
                uid             TEXT,
                updated_at      REAL
            )
            """, nil, nil, nil)
        _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_reservations_uid ON reservations(uid)", nil, nil, nil)
        _ = sqlite3_exec(db, "UPDATE targets SET sort_order = id WHERE sort_order IS NULL", nil, nil, nil)

        // When an allocation started and, once retired, when it finished. Needed for the historical
        // "allocated vs spent" view: without a start there's no span to measure over.
        //
        // created_at backfills to NOW for existing rows rather than to their real creation time,
        // which isn't recorded. Their history therefore begins today — wrong but bounded, and the
        // alternative (guessing) would be worse.
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN created_at REAL", nil, nil, nil)
        _ = sqlite3_exec(db, "ALTER TABLE targets ADD COLUMN completed_at REAL", nil, nil, nil)
        _ = sqlite3_exec(db, "UPDATE targets SET created_at = strftime('%s','now') WHERE created_at IS NULL", nil, nil, nil)

        // ONE target per subject — the period is a property of it, not part of its identity.
        //
        // Scoped to LIVE allocations only: retiring one and starting a fresh allocation for the same
        // subject later is the normal case, and a plain unique index would forbid it.
        _ = sqlite3_exec(db, "DROP INDEX IF EXISTS idx_targets_one_per_subject", nil, nil, nil)
        //
        // Keying on (subject, period) meant changing the period in the editor INSERTED a second
        // target instead of moving the existing one, and the editor only ever showed the first: the
        // extra became invisible and un-editable while still appearing in the metrics list. It also
        // let one subject carry contradictory budgets ("<=1h/week" and ">=1h/day" at once).
        //
        // Collapse any pre-existing duplicates first, keeping the newest (the latest intent) — the
        // unique index below would otherwise fail and leave the old one in place.
        _ = sqlite3_exec(db, "DELETE FROM targets WHERE id NOT IN (SELECT MAX(id) FROM targets GROUP BY subject_kind, subject_id)", nil, nil, nil)
        _ = sqlite3_exec(db, "DROP INDEX IF EXISTS idx_targets_subject", nil, nil, nil)
        _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_targets_one_live_per_subject ON targets(subject_kind, subject_id) WHERE completed_at IS NULL", nil, nil, nil)
        _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_targets_uid ON targets(uid)", nil, nil, nil)

        // Notes written while using the app. Its own table rather than a flag on an existing
        // row: a note has no duration and is never aggregated, so keeping it out of the
        // interval tables means it cannot accidentally land in a time total.
        _ = sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS feedback (id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL, device_id TEXT, created_at REAL NOT NULL, resolved_at REAL, uid TEXT, updated_at REAL)", nil, nil, nil)
        // Preferences that have to agree across devices. Keyed by NAME, not by a uid: unlike a row
        // id, a setting's key already means the same thing everywhere, so there's nothing to
        // translate and no tombstone to keep (a deleted preference is just its default).
        _ = sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS settings (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL,
                updated_at REAL NOT NULL)
            """, nil, nil, nil)

        // Images pasted onto a note. Bytes live next to the database, keyed by uid; this table is
        // only the manifest, small enough to ride the sync payload.
        _ = sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS feedback_attachments (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                feedback_uid TEXT NOT NULL,
                uid TEXT,
                filename TEXT NOT NULL,
                byte_size INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL,
                updated_at REAL,
                uploaded_at REAL)
            """, nil, nil, nil)
        _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_feedback_attachments_uid ON feedback_attachments(uid)", nil, nil, nil)
        _ = sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_feedback_attachments_note ON feedback_attachments(feedback_uid)", nil, nil, nil)

        // Which app the note is about — added later, so it's a migration for existing notes and
        // stays NULL on them rather than being guessed from the device that wrote them.
        _ = sqlite3_exec(db, "ALTER TABLE feedback ADD COLUMN platform TEXT", nil, nil, nil)

        // The number a note is CALLED. Not its row id: that's a local autoincrement, so the same
        // note was "#41" here and something else on the phone — and notes refer to each other by
        // number ("for issue 47…"), which made those references ambiguous about which device's
        // numbering they meant. This one is assigned once and travels.
        _ = sqlite3_exec(db, "ALTER TABLE feedback ADD COLUMN seq INTEGER", nil, nil, nil)
        // Backfill from the row id. On the Mac where the existing references were written this
        // reproduces exactly the numbers already in use, so nothing that says "issue 47" breaks.
        _ = sqlite3_exec(db, "UPDATE feedback SET seq = id WHERE seq IS NULL", nil, nil, nil)
        _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_feedback_uid ON feedback(uid)", nil, nil, nil)

        try backfillSyncColumns()
    }

    /// Give pre-sync rows a `uid` and `updated_at` once. Idempotent: only touches NULLs, so it's
    /// a no-op on every launch after the first.
    private func backfillSyncColumns() throws {
        let now = Date().timeIntervalSince1970
        // tags/tag_links/targets included: a row with no uid can't be addressed by a peer, so it
        // would stay invisible to sync forever.
        for table in ["intervals", "projects", "task_projects", "tags", "tag_links", "targets",
                      "feedback", "reservations"] {
            let stmt = try prepare("SELECT id FROM \(table) WHERE uid IS NULL")
            var ids: [Int64] = []
            while sqlite3_step(stmt) == SQLITE_ROW { ids.append(sqlite3_column_int64(stmt, 0)) }
            sqlite3_finalize(stmt)
            guard !ids.isEmpty else { continue }
            try transaction {
                for id in ids {
                    let up = try prepare("UPDATE \(table) SET uid = ? WHERE id = ?")
                    bindText(up, 1, UUID().uuidString)
                    sqlite3_bind_int64(up, 2, id)
                    try step(up)
                    sqlite3_finalize(up)
                }
            }
        }
        // Every pre-existing interval was, by definition, recorded on THIS device: attribution
        // only just started, and no other device could have written to this file before it synced.
        // Leaving them NULL would show all existing history as "unknown".
        if let localDeviceID {
            let stmt = try prepare("UPDATE intervals SET device_id = ? WHERE device_id IS NULL")
            bindText(stmt, 1, localDeviceID)
            try step(stmt)
            sqlite3_finalize(stmt)
        }

        // Seed updated_at so LWW has a baseline; real edits overwrite it.
        for table in ["projects", "task_projects", "tags", "tag_links", "targets", "feedback"] {
            let stmt = try prepare("UPDATE \(table) SET updated_at = ? WHERE updated_at IS NULL")
            sqlite3_bind_double(stmt, 1, now)
            try step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    // MARK: - Projects

    @discardableResult
    /// Find an existing task by name within a group, case-insensitively. `taskProjectID` nil means
    /// Inbox, and matches only other Inbox tasks — the same name in two different projects is two
    /// legitimately different tasks ("review" under `work` vs under `home`).
    ///
    /// Archived tasks are excluded: archiving is how a task is put out of the way, so silently
    /// resurrecting one would be surprising. Finished tasks DO match — a finished task is a
    /// completed instance of the same thing, so re-adding it should reopen it rather than fork the
    /// history in two.
    /// The task of this name in this group, live or archived — a live one preferred when both exist.
    ///
    /// Archived tasks used to be skipped here, so "create `standup`" next to an archived `standup` made a
    /// second task with the same name, and the work's history ended up split across the two. The caller
    /// brings an archived match back instead.
    public func task(named name: String, inGroup taskProjectID: Int64?) throws -> Project? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let groupClause = taskProjectID == nil ? "task_project_id IS NULL" : "task_project_id = ?"
        let stmt = try prepare("SELECT id FROM projects WHERE name = ? COLLATE NOCASE "
                               + "AND \(groupClause) ORDER BY archived ASC, id ASC LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, trimmed)
        if let taskProjectID { sqlite3_bind_int64(stmt, 2, taskProjectID) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let id = sqlite3_column_int64(stmt, 0)
        return try listProjects(includeArchived: true).first { $0.id == id }
    }

    /// Create a task, or reuse the one that already has this name in the same group.
    ///
    /// Reuse rather than duplicate, mirroring how `upsertTaskProject` treats groups: typing a name
    /// you already have almost always means "this thing again", and a twin task splits its history
    /// across two rows that both show partial totals. Cross-device twins are a separate problem —
    /// neither device can see the other's tasks until a sync, and tasks never merge by name.
    ///
    /// A reused task is unfinished on return, so re-adding a completed task reopens it.
    public func createProject(name: String, colorHex: String,
                             inGroup taskProjectID: Int64? = nil) throws -> Int64 {
        if let existing = try task(named: name, inGroup: taskProjectID) {
            if existing.archived { try setProjectArchived(id: existing.id, archived: false) }
            if existing.finished { try setProjectFinished(id: existing.id, finished: false) }
            return existing.id
        }
        // `inGroup` also ASSIGNS the group, not just scopes the duplicate lookup. Doing only the
        // lookup meant a caller that forgot the follow-up `setTaskProject` created the task in Inbox
        // while believing it was filed — and the next create with the same name then didn't match it.
        let sql = "INSERT INTO projects (name, color_hex, sort_order, task_project_id, uid, updated_at) VALUES (?, ?, (SELECT COALESCE(MAX(sort_order), -1) + 1 FROM projects), ?, ?, ?)"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name)
        bindText(stmt, 2, colorHex)
        if let taskProjectID { sqlite3_bind_int64(stmt, 3, taskProjectID) }
        else { sqlite3_bind_null(stmt, 3) }
        bindText(stmt, 4, UUID().uuidString)
        sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
        try step(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    public func renameProject(id: Int64, name: String) throws {
        let stmt = try prepare("UPDATE projects SET name = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    public func setProjectColor(id: Int64, colorHex: String) throws {
        let stmt = try prepare("UPDATE projects SET color_hex = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, colorHex)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    public func setProjectArchived(id: Int64, archived: Bool) throws {
        let stmt = try prepare("UPDATE projects SET archived = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, archived ? 1 : 0)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    /// Mark finished/unfinished, stamping when it happened so Today can drop it tomorrow.
    public func setProjectFinished(id: Int64, finished: Bool, at date: Date = Date()) throws {
        let stmt = try prepare("UPDATE projects SET finished = ?, finished_at = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, finished ? 1 : 0)
        if finished { sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970) }
        else { sqlite3_bind_null(stmt, 2) }
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 4, id)
        try step(stmt)
    }

    /// Delete all of a task's intervals (reset its tracked time to zero) but keep the task.
    public func resetProjectIntervals(id: Int64) throws {
        try transaction {
            for uid in try intervalUIDsLocked(projectID: id) {
                try recordTombstoneLocked(uid: uid, kind: "interval")
            }
            let stmt = try prepare("DELETE FROM intervals WHERE project_id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            try step(stmt)
        }
    }

    /// Delete ONE interval. Destructive: this removes recorded time, and there's no undo.
    ///
    /// Refuses to delete the RUNNING interval — the timer would keep ticking against a row that no
    /// longer exists, and the engine's restore-on-launch would find nothing. Stop the timer first.
    /// Returns false if the id doesn't exist or is the running one.
    @discardableResult
    public func deleteInterval(id: Int64) throws -> Bool {
        var deleted = false
        try transaction {
            let check = try prepare("SELECT running FROM intervals WHERE id = ?")
            sqlite3_bind_int64(check, 1, id)
            let found = sqlite3_step(check) == SQLITE_ROW
            let running = found && sqlite3_column_int(check, 0) == 1
            sqlite3_finalize(check)
            guard found, !running else { return }

            // Tombstone before deleting — afterwards the uid is gone, and without it the other
            // device's log would simply re-add the row on the next sync.
            try recordTombstoneLocked(uid: try uidLocked(table: "intervals", id: id), kind: "interval")
            let stmt = try prepare("DELETE FROM intervals WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            try step(stmt)
            deleted = true
        }
        return deleted
    }

    /// Permanently delete a project and all its intervals. Destructive — removes time history.
    /// Why `mergeTask` declined, in words a shell user can act on.
    public enum StoreError: Error, CustomStringConvertible {
        case mergeRefused(String)
        public var description: String {
            switch self { case .mergeRefused(let why): return "merge refused: \(why)" }
        }
    }

    /// Fold one task into another: its intervals move to `into`, then it is deleted.
    ///
    /// For the duplicates an older rule created — a second task with the same name as an archived one,
    /// splitting a single piece of work's history in two. Each interval is tombstoned and re-inserted
    /// under the keeper rather than re-pointed in place: intervals are immutable synced facts, so an
    /// in-place `UPDATE project_id` would be undone by the next merge from a device still holding the
    /// original row. The recording device is carried over, since the work is still that device's.
    ///
    /// Refuses a running interval (its end moves with the clock) and a task with an allocation or tag
    /// pointing at it, which would need a decision about where those go rather than silently following.
    /// Returns the number of intervals moved.
    @discardableResult
    public func mergeTask(id from: Int64, into keeper: Int64) throws -> Int {
        guard from != keeper else { return 0 }
        let tasks = try listProjects(includeArchived: true)
        guard tasks.contains(where: { $0.id == from }), tasks.contains(where: { $0.id == keeper }) else {
            throw StoreError.mergeRefused("both tasks must exist")
        }
        let mine = try intervals().filter { $0.projectID == from }
        guard !mine.contains(where: { $0.end == nil }) else {
            throw StoreError.mergeRefused("task \(from) has a running interval")
        }
        if try listTargets(includeCompleted: true).contains(where: { $0.subject == .task(from) }) {
            throw StoreError.mergeRefused("task \(from) has an allocation")
        }
        let tagged = try prepare("SELECT COUNT(*) FROM tag_links WHERE subject_kind = 'task' AND subject_id = ?")
        sqlite3_bind_int64(tagged, 1, from)
        let hasTags = sqlite3_step(tagged) == SQLITE_ROW && sqlite3_column_int64(tagged, 0) > 0
        sqlite3_finalize(tagged)
        guard !hasTags else { throw StoreError.mergeRefused("task \(from) has tags") }

        var uids: [Int64: String] = [:]
        for (interval, uid) in try intervalsWithUIDs() where interval.projectID == from {
            uids[interval.id] = uid
        }
        try transaction {
            for interval in mine {
                guard let end = interval.end else { continue }
                try recordTombstoneLocked(uid: uids[interval.id], kind: "interval")
                let del = try prepare("DELETE FROM intervals WHERE id = ?")
                defer { sqlite3_finalize(del) }
                sqlite3_bind_int64(del, 1, interval.id)
                try step(del)
                try insertClosedIntervalLocked(projectID: keeper, start: interval.start, end: end,
                                               deviceID: interval.deviceID)
            }
        }
        // Now empty, so this tombstones only the task itself.
        try deleteProject(id: from)
        return mine.count
    }

    public func deleteProject(id: Int64) throws {
        try transaction {
            try detachSubjectLocked(.task(id))
            // Tombstone before deleting — afterwards the uids are gone.
            try recordTombstoneLocked(uid: try uidLocked(table: "projects", id: id), kind: "task")
            for uid in try intervalUIDsLocked(projectID: id) {
                try recordTombstoneLocked(uid: uid, kind: "interval")
            }
            let del1 = try prepare("DELETE FROM intervals WHERE project_id = ?")
            sqlite3_bind_int64(del1, 1, id)
            try step(del1)
            sqlite3_finalize(del1)

            let del2 = try prepare("DELETE FROM projects WHERE id = ?")
            sqlite3_bind_int64(del2, 1, id)
            try step(del2)
            sqlite3_finalize(del2)
        }
    }



    // MARK: - Sync introspection

    /// Rows carrying a sync uid. Public so tests can assert the invariant that every row has one.
    public func uidCount(table: String) throws -> Int {
        try scalarInt("SELECT count(uid) FROM \(table)")
    }

    public func distinctUIDCount(table: String) throws -> Int {
        try scalarInt("SELECT count(DISTINCT uid) FROM \(table)")
    }

    /// LWW timestamp for a row, nil if unset.
    public func updatedAt(table: String, id: Int64) throws -> TimeInterval? {
        let stmt = try prepare("SELECT updated_at FROM \(table) WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, 0)
    }

    /// Every value of a single TEXT column. Used to collect uids before deleting their rows.
    private func scalarTexts(_ sql: String) throws -> [String] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if sqlite3_column_type(stmt, 0) != SQLITE_NULL { out.append(text(stmt, 0)) }
        }
        return out
    }

    private func scalarInt(_ sql: String) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }


    // MARK: - Merge primitives (used by sync; no networking here)

    /// Every interval with its sync uid — the export half of a sync payload.
    public func intervalsWithUIDs() throws -> [(interval: Interval, uid: String)] {
        let stmt = try prepare("SELECT id, project_id, start_utc, end_utc, uid, device_id FROM intervals WHERE uid IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var out: [(Interval, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let iv = Interval(
                id: sqlite3_column_int64(stmt, 0),
                projectID: sqlite3_column_int64(stmt, 1),
                start: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                end: sqlite3_column_type(stmt, 3) == SQLITE_NULL
                    ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
                deviceID: sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : text(stmt, 5)
            )
            out.append((iv, text(stmt, 4)))
        }
        return out
    }

    public func uidsPresent(table: String) throws -> Set<String> {
        let stmt = try prepare("SELECT uid FROM \(table) WHERE uid IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW { out.insert(text(stmt, 0)) }
        return out
    }

    /// Local id for a uid, if we already have that row.
    public func localID(table: String, uid: String) throws -> Int64? {
        let stmt = try prepare("SELECT id FROM \(table) WHERE uid = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, uid)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    /// Insert a task that came from another device, preserving its uid so both sides agree on
    /// identity. Tasks are NOT merged by name: two devices may legitimately have distinct tasks
    /// with the same name, and fusing them would mix unrelated time irreversibly.
    @discardableResult
    public func insertRemoteTask(uid: String, name: String, colorHex: String, sortOrder: Int,
                                 archived: Bool, finished: Bool, finishedAt: Date?,
                                 taskProjectID: Int64?, updatedAt: TimeInterval) throws -> Int64 {
        let stmt = try prepare("""
            INSERT INTO projects (name, color_hex, sort_order, archived, finished, finished_at,
                                  task_project_id, uid, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name)
        bindText(stmt, 2, colorHex)
        sqlite3_bind_int(stmt, 3, Int32(sortOrder))
        sqlite3_bind_int(stmt, 4, archived ? 1 : 0)
        sqlite3_bind_int(stmt, 5, finished ? 1 : 0)
        if let finishedAt { sqlite3_bind_double(stmt, 6, finishedAt.timeIntervalSince1970) }
        else { sqlite3_bind_null(stmt, 6) }
        if let taskProjectID { sqlite3_bind_int64(stmt, 7, taskProjectID) } else { sqlite3_bind_null(stmt, 7) }
        bindText(stmt, 8, uid)
        sqlite3_bind_double(stmt, 9, updatedAt)
        try step(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    /// Insert a closed interval from another device under its own uid. Never inserts a *running*
    /// interval: only one timer runs across all devices, and liveness is handled separately.
    /// `deviceID` is the device that ORIGINALLY recorded it, not the one merging — otherwise every
    /// interval would end up attributed to whichever device happened to sync it.
    public func insertRemoteInterval(uid: String, projectID: Int64, start: Date, end: Date,
                                     deviceID: String? = nil) throws {
        let stmt = try prepare("INSERT INTO intervals (project_id, start_utc, end_utc, running, uid, device_id) VALUES (?, ?, ?, 0, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, projectID)
        sqlite3_bind_double(stmt, 2, start.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 3, end.timeIntervalSince1970)
        bindText(stmt, 4, uid)
        if let deviceID { bindText(stmt, 5, deviceID) } else { sqlite3_bind_null(stmt, 5) }
        try step(stmt)
    }

    /// Apply a remote task edit if it's newer than ours (last-write-wins on `updated_at`).
    /// Returns true when the remote version won.
    @discardableResult
    /// `taskProjectID` is included: without it, moving a task between projects never propagated —
    /// every other field synced while the assignment stayed pinned to whatever each device had.
    public func applyRemoteTaskEdit(uid: String, name: String, colorHex: String, archived: Bool,
                                    finished: Bool, finishedAt: Date?, taskProjectID: Int64?,
                                    remoteUpdatedAt: TimeInterval) throws -> Bool {
        guard let id = try localID(table: "projects", uid: uid) else { return false }
        let mine = try updatedAt(table: "projects", id: id) ?? 0
        guard remoteUpdatedAt > mine else { return false }
        let stmt = try prepare("""
            UPDATE projects SET name = ?, color_hex = ?, archived = ?, finished = ?,
                                finished_at = ?, task_project_id = ?, updated_at = ? WHERE id = ?
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name)
        bindText(stmt, 2, colorHex)
        sqlite3_bind_int(stmt, 3, archived ? 1 : 0)
        sqlite3_bind_int(stmt, 4, finished ? 1 : 0)
        if let finishedAt { sqlite3_bind_double(stmt, 5, finishedAt.timeIntervalSince1970) }
        else { sqlite3_bind_null(stmt, 5) }
        if let taskProjectID { sqlite3_bind_int64(stmt, 6, taskProjectID) }
        else { sqlite3_bind_null(stmt, 6) }
        sqlite3_bind_double(stmt, 7, remoteUpdatedAt)
        sqlite3_bind_int64(stmt, 8, id)
        try step(stmt)
        return true
    }

    /// Delete whatever a remote tombstone refers to, and keep the tombstone so it propagates on.
    /// Apply a remote PROJECT edit if newer (LWW). Renames must not collide with the
    /// case-insensitive unique index, so a clashing name is left alone rather than throwing.
    @discardableResult
    public func applyRemoteProjectEdit(uid: String, name: String, colorHex: String,
                                       sortOrder: Int, remoteUpdatedAt: TimeInterval) throws -> Bool {
        guard let id = try localID(table: "task_projects", uid: uid) else { return false }
        let mine = try updatedAt(table: "task_projects", id: id) ?? 0
        guard remoteUpdatedAt > mine else { return false }
        // A different project already holding this name would violate the unique index.
        if let clash = try taskProject(named: name), clash.id != id { return false }
        let stmt = try prepare("""
            UPDATE task_projects SET name = ?, color_hex = ?, sort_order = ?, updated_at = ?
            WHERE id = ?
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name.trimmingCharacters(in: .whitespaces))
        bindText(stmt, 2, colorHex)
        sqlite3_bind_int(stmt, 3, Int32(sortOrder))
        sqlite3_bind_double(stmt, 4, remoteUpdatedAt)
        sqlite3_bind_int64(stmt, 5, id)
        try step(stmt)
        return true
    }

    public func applyRemoteTombstone(uid: String, kind: String, deletedAt: TimeInterval) throws {
        try transaction {
            let table: String
            switch kind {
            case "interval": table = "intervals"
            case "task": table = "projects"
            case "task_project": table = "task_projects"
            case "tag": table = "tags"
            case "tag_link": table = "tag_links"
            case "target": table = "targets"
            case "feedback": table = "feedback"
            case "feedback_attachment": table = "feedback_attachments"
            case "reservation": table = "reservations"
            default: return          // an unknown kind from a newer build: record it, touch nothing
            }
            if let id = try localID(table: table, uid: uid) {
                if table == "feedback_attachments" {
                    // The bytes are a file, not a row, so the cascade has to be done by hand.
                    try? FileManager.default.removeItem(at: fileURL(forAttachment: uid))
                }
                if table == "feedback" {
                    // Same reasoning as a local delete: drop the note's images rather than leaving
                    // them in the manifest as permanent orphans.
                    let images = (try attachmentsByFeedbackUID()[uid]) ?? []
                    for a in images {
                        try? FileManager.default.removeItem(at: fileURL(forAttachment: a.uid))
                        let d = try prepare("DELETE FROM feedback_attachments WHERE id = ?")
                        sqlite3_bind_int64(d, 1, a.id)
                        try step(d)
                        sqlite3_finalize(d)
                    }
                }
                if table == "projects" {
                    // Deleting a task takes its intervals with it, same as a local delete.
                    let d = try prepare("DELETE FROM intervals WHERE project_id = ?")
                    sqlite3_bind_int64(d, 1, id)
                    try step(d)
                    sqlite3_finalize(d)
                }
                if table == "task_projects" {
                    // Release tasks still sitting in this group BEFORE removing it, mirroring
                    // `deleteTaskProject`. Without this the DELETE violated
                    // projects.task_project_id -> task_projects(id) and threw SQLITE_CONSTRAINT,
                    // aborting the whole merge transaction — so one deleted group anywhere stopped
                    // that device syncing at all until the group came back.
                    //
                    // Only rows pointing AT this group are touched, so a task moved elsewhere in
                    // the meantime keeps its new group.
                    let clear = try prepare("UPDATE projects SET task_project_id = NULL, updated_at = ? WHERE task_project_id = ?")
                    sqlite3_bind_double(clear, 1, Date().timeIntervalSince1970)
                    sqlite3_bind_int64(clear, 2, id)
                    try step(clear)
                    sqlite3_finalize(clear)
                }
                if table == "tags" {
                    // Drop what POINTS AT the tag before the tag itself: tag_links.tag_id is a
                    // foreign key and keys are ON, so deleting the tag first throws — the same trap
                    // that broke a remote group delete, and with the same blast radius, since the
                    // merge is one transaction and the violation aborts all of it.
                    for sql in ["DELETE FROM tag_links WHERE tag_id = ?",
                                "DELETE FROM targets WHERE subject_kind = 'tag' AND subject_id = ?"] {
                        let d = try prepare(sql)
                        sqlite3_bind_int64(d, 1, id)
                        try step(d)
                        sqlite3_finalize(d)
                    }
                }
                if table == "projects" || table == "task_projects" {
                    // A deleted task or project can still be a tag link's or a budget's subject.
                    // Those aren't foreign keys (subject_id is polymorphic) so they wouldn't throw —
                    // they'd linger pointing at a row that no longer exists, and an unresolvable
                    // target silently vanishes from the UI while sitting in the database.
                    let kindName = table == "projects" ? "task" : "project"
                    for t in ["tag_links", "targets"] {
                        let d = try prepare("DELETE FROM \(t) WHERE subject_kind = ? AND subject_id = ?")
                        bindText(d, 1, kindName)
                        sqlite3_bind_int64(d, 2, id)
                        try step(d)
                        sqlite3_finalize(d)
                    }
                }
                let del = try prepare("DELETE FROM \(table) WHERE id = ?")
                sqlite3_bind_int64(del, 1, id)
                try step(del)
                sqlite3_finalize(del)
            }
            let t = try prepare("INSERT OR REPLACE INTO tombstones (uid, kind, deleted_at) VALUES (?, ?, ?)")
            bindText(t, 1, uid)
            bindText(t, 2, kind)
            sqlite3_bind_double(t, 3, deletedAt)
            try step(t)
            sqlite3_finalize(t)
        }
    }

    /// A task's uid, for building a payload.
    public func uid(table: String, id: Int64) throws -> String? {
        try uidLocked(table: table, id: id)
    }

    // MARK: - Tombstones (so deletes survive a merge)

    /// Record that `uid` was deleted. Without this, the other device's log re-adds the row on the
    /// next merge and the delete silently undoes itself.
    private func recordTombstoneLocked(uid: String?, kind: String) throws {
        guard let uid else { return }   // pre-migration row with no uid: nothing to tombstone
        let stmt = try prepare("INSERT OR REPLACE INTO tombstones (uid, kind, deleted_at) VALUES (?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, uid)
        bindText(stmt, 2, kind)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        try step(stmt)
    }

    private func intervalUIDsLocked(projectID: Int64) throws -> [String] {
        let stmt = try prepare("SELECT uid FROM intervals WHERE project_id = ? AND uid IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, projectID)
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(text(stmt, 0)) }
        return out
    }

    private func uidLocked(table: String, id: Int64) throws -> String? {
        let stmt = try prepare("SELECT uid FROM \(table) WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return text(stmt, 0)
    }


    /// Tombstones as payload records.
    public func tombstoneRecords() throws -> [SyncPayload.TombstoneRecord] {
        let stmt = try prepare("SELECT uid, kind, deleted_at FROM tombstones")
        defer { sqlite3_finalize(stmt) }
        var out: [SyncPayload.TombstoneRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(.init(uid: text(stmt, 0), kind: text(stmt, 1),
                             deletedAt: sqlite3_column_double(stmt, 2)))
        }
        return out
    }

    /// uids of everything deleted locally — the delete half of a sync payload.
    public func tombstoneUIDs(kind: String? = nil) throws -> [String] {
        let sql = kind == nil
            ? "SELECT uid FROM tombstones"
            : "SELECT uid FROM tombstones WHERE kind = ?"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let kind { bindText(stmt, 1, kind) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(text(stmt, 0)) }
        return out
    }

    // MARK: - Task projects (grouping above tasks)

    /// Find-or-create by name, so "assign to a group" and "create a group" are one action.
    @discardableResult
    public func upsertTaskProject(name: String, colorHex: String) throws -> Int64 {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if let existing = try taskProject(named: trimmed) { return existing.id }
        let stmt = try prepare("""
            INSERT INTO task_projects (name, color_hex, sort_order, uid, updated_at)
            VALUES (?, ?, (SELECT COALESCE(MAX(sort_order), -1) + 1 FROM task_projects), ?, ?)
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, trimmed)
        bindText(stmt, 2, colorHex)
        bindText(stmt, 3, UUID().uuidString)
        sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        try step(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    public func taskProject(named name: String) throws -> TaskProject? {
        let stmt = try prepare("SELECT id, name, color_hex, sort_order FROM task_projects WHERE name = ? COLLATE NOCASE")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name.trimmingCharacters(in: .whitespaces))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return TaskProject(id: sqlite3_column_int64(stmt, 0), name: text(stmt, 1),
                           colorHex: text(stmt, 2), sortOrder: Int(sqlite3_column_int(stmt, 3)))
    }

    public func listTaskProjects() throws -> [TaskProject] {
        let stmt = try prepare("SELECT id, name, color_hex, sort_order FROM task_projects ORDER BY sort_order ASC, id ASC")
        defer { sqlite3_finalize(stmt) }
        var rows: [TaskProject] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(TaskProject(id: sqlite3_column_int64(stmt, 0), name: text(stmt, 1),
                                    colorHex: text(stmt, 2), sortOrder: Int(sqlite3_column_int(stmt, 3))))
        }
        return rows
    }

    /// Move a task into a group, or to Inbox with `nil`. Intervals are never touched, so this
    /// retroactively re-buckets all of the task's history.
    public func setTaskProject(taskID: Int64, taskProjectID: Int64?) throws {
        let stmt = try prepare("UPDATE projects SET task_project_id = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        if let taskProjectID { sqlite3_bind_int64(stmt, 1, taskProjectID) } else { sqlite3_bind_null(stmt, 1) }
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, taskID)
        try step(stmt)
    }

    /// Persist a new display order for groups (index in `orderedIDs` becomes `sort_order`).
    public func setTaskProjectOrder(_ orderedIDs: [Int64]) throws {
        try transaction {
            for (index, id) in orderedIDs.enumerated() {
                let stmt = try prepare("UPDATE task_projects SET sort_order = ?, updated_at = ? WHERE id = ?")
                sqlite3_bind_int(stmt, 1, Int32(index))
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 3, id)
                try step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    /// Insert a project from another device PRESERVING its uid, so both sides share one identity.
    ///
    /// `upsertTaskProject` mints a fresh uid, which meant a merged project had a different uid on
    /// each device — so later renames could never be matched by uid and arrived as new projects
    /// instead, leaving duplicates behind.
    @discardableResult
    public func insertRemoteTaskProject(uid: String, name: String, colorHex: String,
                                       sortOrder: Int, updatedAt: TimeInterval) throws -> Int64 {
        let stmt = try prepare("""
            INSERT INTO task_projects (name, color_hex, sort_order, uid, updated_at)
            VALUES (?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name.trimmingCharacters(in: .whitespaces))
        bindText(stmt, 2, colorHex)
        sqlite3_bind_int(stmt, 3, Int32(sortOrder))
        bindText(stmt, 4, uid)
        sqlite3_bind_double(stmt, 5, updatedAt)
        try step(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    /// Adopt a remote uid for a project we matched by NAME, so the two devices converge on one
    /// identity and subsequent renames match by uid instead of duplicating.
    public func adoptTaskProjectUID(id: Int64, uid: String) throws {
        let stmt = try prepare("UPDATE task_projects SET uid = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, uid)
        sqlite3_bind_int64(stmt, 2, id)
        try step(stmt)
    }

    public func renameTaskProject(id: Int64, name: String) throws {
        let stmt = try prepare("UPDATE task_projects SET name = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name.trimmingCharacters(in: .whitespaces))
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    public func setTaskProjectColor(id: Int64, colorHex: String) throws {
        let stmt = try prepare("UPDATE task_projects SET color_hex = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, colorHex)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    /// Delete a group. Its tasks fall back to Inbox — deleting a grouping must never delete
    /// tracked time.
    public func deleteTaskProject(id: Int64) throws {
        try transaction {
            let clear = try prepare("UPDATE projects SET task_project_id = NULL, updated_at = ? WHERE task_project_id = ?")
            sqlite3_bind_double(clear, 1, Date().timeIntervalSince1970)
            sqlite3_bind_int64(clear, 2, id)
            try step(clear)
            sqlite3_finalize(clear)

            try detachSubjectLocked(.project(id))
            try recordTombstoneLocked(uid: try uidLocked(table: "task_projects", id: id),
                                      kind: "task_project")
            let del = try prepare("DELETE FROM task_projects WHERE id = ?")
            sqlite3_bind_int64(del, 1, id)
            try step(del)
            sqlite3_finalize(del)
        }
    }

    public func setProjectOrder(id: Int64, sortOrder: Int) throws {
        let stmt = try prepare("UPDATE projects SET sort_order = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(sortOrder))
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    public func listProjects(includeArchived: Bool = false) throws -> [Project] {
        let sql = """
        SELECT id, name, color_hex, sort_order, archived, finished, finished_at, task_project_id
        FROM projects
        \(includeArchived ? "" : "WHERE archived = 0")
        ORDER BY sort_order ASC, id ASC
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var rows: [Project] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(Project(
                id: sqlite3_column_int64(stmt, 0),
                name: text(stmt, 1),
                colorHex: text(stmt, 2),
                sortOrder: Int(sqlite3_column_int(stmt, 3)),
                archived: sqlite3_column_int(stmt, 4) != 0,
                finished: sqlite3_column_int(stmt, 5) != 0,
                finishedAt: sqlite3_column_type(stmt, 6) == SQLITE_NULL
                    ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
                taskProjectID: sqlite3_column_type(stmt, 7) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(stmt, 7)
            ))
        }
        return rows
    }

    // MARK: - Timer write path

    /// The currently-running interval, if any.
    public func openInterval() throws -> RunningInterval? {
        let stmt = try prepare("SELECT id, project_id, start_utc FROM intervals WHERE running = 1 LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return RunningInterval(
            id: sqlite3_column_int64(stmt, 0),
            projectID: sqlite3_column_int64(stmt, 1),
            start: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
        )
    }

    /// When the running SESSION began: the open row's start, walked back through the closed blocks it
    /// was rolled out of — same task, same device, abutting within a second, `OverlapResolver`'s rule.
    ///
    /// This, not the open row's start, is what a device must claim and compare in a takeover. The row
    /// start jumps forward at every 20-minute roll, so a phone that rolled a block looked as if it had
    /// started AFTER the Mac you'd just switched to, and took the timer back from it.
    public func openSessionStart() throws -> Date? {
        guard let open = try openInterval() else { return nil }
        let stmt = try prepare("""
            SELECT start_utc FROM intervals
            WHERE running = 0 AND project_id = ? AND end_utc BETWEEN ? AND ?
              AND COALESCE(device_id, '') = (SELECT COALESCE(device_id, '') FROM intervals WHERE id = ?)
            ORDER BY end_utc DESC LIMIT 1
            """)
        defer { sqlite3_finalize(stmt) }
        var start = open.start
        // Bounded like `rollOpenInterval`: a session is never thousands of blocks long.
        for _ in 0..<500 {
            sqlite3_reset(stmt)
            sqlite3_bind_int64(stmt, 1, open.projectID)
            sqlite3_bind_double(stmt, 2, start.timeIntervalSince1970 - 1)
            sqlite3_bind_double(stmt, 3, start.timeIntervalSince1970 + 1)
            sqlite3_bind_int64(stmt, 4, open.id)
            guard sqlite3_step(stmt) == SQLITE_ROW else { break }
            let earlier = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0))
            guard earlier < start else { break }
            start = earlier
        }
        return start
    }

    /// Close any open interval and open a new one for `projectID`, atomically. This is the
    /// single "context switch" operation; the DB unique index guarantees only one open row.
    public func switchTo(projectID: Int64, at now: Date = Date()) throws {
        try transaction {
            try closeOpenIntervalLocked(at: now)
            let stmt = try prepare("INSERT INTO intervals (project_id, start_utc, end_utc, running, uid, device_id) VALUES (?, ?, NULL, 1, ?, ?)")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, projectID)
            sqlite3_bind_double(stmt, 2, now.timeIntervalSince1970)
            bindText(stmt, 3, UUID().uuidString)
            if let localDeviceID { bindText(stmt, 4, localDeviceID) } else { sqlite3_bind_null(stmt, 4) }
            try step(stmt)
        }
    }

    /// Stop the running interval (if any). No-op when nothing is running.
    public func stopOpenInterval(at now: Date = Date()) throws {
        try transaction {
            try closeOpenIntervalLocked(at: now)
        }
    }

    /// Break a long run into consecutive `chunkSeconds` blocks, keeping the timer going.
    ///
    /// Returns how many boundaries were crossed, so a caller can tell whether anything changed.
    ///
    /// ## Why this exists
    ///
    /// The alternative was a prompt: after N minutes, ask "still working?" and pause if unanswered. That
    /// is unusable in the situation it most needs to handle — you can't answer a prompt while driving,
    /// and an unanswered prompt silently discards real time. Rolling the interval instead never loses
    /// time and never interrupts: a forgotten timer leaves a row of equal blocks, and deleting the two
    /// or three that shouldn't be there is a 5-second correction with the sessions list already built
    /// for it. Over-recording that's easy to trim beats under-recording you can't recover.
    ///
    /// The timer is NOT stopped and nothing is lost: the closing block ends exactly where the next one
    /// begins, so the union is identical to one long interval — every aggregation reads the same total.
    ///
    /// Takeover is unaffected and still pauses this device: `TakeoverPolicy` is about two devices
    /// claiming one timer, which is a correctness rule, not a guess about attention.
    ///
    /// Loops rather than closing one chunk, so a device that was asleep or suspended for hours catches
    /// up in a single call instead of leaving one oversized block behind.
    @discardableResult
    public func rollOpenInterval(chunkSeconds: TimeInterval, now: Date = Date()) throws -> Int {
        guard chunkSeconds >= 60 else { return 0 }
        var rolled = 0
        try transaction {
            while let open = try openIntervalLocked() {
                let boundary = open.start.addingTimeInterval(chunkSeconds)
                // Strictly in the past: a boundary exactly at `now` would produce a zero-length
                // successor and roll again on the next call forever.
                guard boundary < now else { break }
                try closeOpenIntervalLocked(at: boundary)
                let stmt = try prepare("INSERT INTO intervals (project_id, start_utc, end_utc, running, uid, device_id) VALUES (?, ?, NULL, 1, ?, ?)")
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, open.projectID)
                sqlite3_bind_double(stmt, 2, boundary.timeIntervalSince1970)
                bindText(stmt, 3, UUID().uuidString)
                if let localDeviceID { bindText(stmt, 4, localDeviceID) } else { sqlite3_bind_null(stmt, 4) }
                try step(stmt)
                rolled += 1
                // Bound the work: a database untouched for a year shouldn't spend a startup writing
                // thousands of rows. Whatever remains is picked up by the next call.
                if rolled >= 500 { break }
            }
        }
        return rolled
    }

    /// `openInterval` without taking a transaction, for use inside one.
    private func openIntervalLocked() throws -> RunningInterval? {
        let stmt = try prepare("SELECT id, project_id, start_utc FROM intervals WHERE running = 1 LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return RunningInterval(
            id: sqlite3_column_int64(stmt, 0),
            projectID: sqlite3_column_int64(stmt, 1),
            start: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)))
    }

    /// Most recent activity time per task id — powers "recently used" ordering in the palette.
    public func lastActivityByProject() throws -> [Int64: Date] {
        let stmt = try prepare("SELECT project_id, MAX(COALESCE(end_utc, start_utc)) FROM intervals GROUP BY project_id")
        defer { sqlite3_finalize(stmt) }
        var map: [Int64: Date] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            map[id] = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
        }
        return map
    }

    /// When each task was written down. Only dormancy needs it, so it's a query rather than another
    /// field on `Project`.
    ///
    /// `created_at` is SQLite text in UTC, so the conversion is left to SQLite (`strftime('%s', …)`)
    /// rather than reconstructing a formatter here. Rows predating the column come back absent.
    /// "1789…,1790…" → dates. Unparseable entries are dropped rather than failing the whole row: a chosen
    /// date that can't be read is one lost day, not a lost allocation.
    static func parseDates(_ raw: String) -> [Date] {
        raw.split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            .map { Date(timeIntervalSince1970: $0) }
            .sorted()
    }

    static func encodeDates(_ dates: [Date]) -> String? {
        guard !dates.isEmpty else { return nil }
        return dates
            .map { Calendar.current.startOfDay(for: $0).timeIntervalSince1970 }
            .sorted()
            .map { String(Int($0)) }
            .joined(separator: ",")
    }

    public func projectCreationDates() throws -> [Int64: Date] {
        let stmt = try prepare("SELECT id, strftime('%s', created_at) FROM projects "
                               + "WHERE created_at IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var map: [Int64: Date] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard sqlite3_column_type(stmt, 1) != SQLITE_NULL else { continue }
            map[sqlite3_column_int64(stmt, 0)] =
                Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
        }
        return map
    }

    /// Start of the earliest recorded interval, if any — bounds the "All time" range.
    public func earliestIntervalStart() throws -> Date? {
        let stmt = try prepare("SELECT MIN(start_utc) FROM intervals")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0))
    }

    /// Insert an already-closed interval at explicit times. For backfilling demo/history data.
    /// Remove `[from, to)` from one interval, keeping whatever falls outside it.
    ///
    /// Deleting a session that the timeline selection has CLIPPED used to be refused outright,
    /// because `deleteInterval` would take the whole underlying interval and not the visible slice —
    /// which is a lie about what the ✕ on that row does. Cutting the slice out is what was actually
    /// meant, and it's the same operation as trimming a mis-recorded block: tombstone the original,
    /// re-insert the surviving pieces under fresh uids.
    ///
    /// Returns the number of pieces left behind (0, 1 or 2). A running interval is refused — its end
    /// moves with the clock, so the slice being cut wouldn't be the slice that was on screen.
    @discardableResult
    public func deleteIntervalSlice(id: Int64, from: Date, to: Date) throws -> Int {
        guard to > from else { return -1 }
        let read = try prepare("SELECT project_id, start_utc, end_utc, device_id, running FROM intervals WHERE id = ?")
        sqlite3_bind_int64(read, 1, id)
        guard sqlite3_step(read) == SQLITE_ROW else { sqlite3_finalize(read); return -1 }
        let projectID = sqlite3_column_int64(read, 0)
        let start = Date(timeIntervalSince1970: sqlite3_column_double(read, 1))
        let endIsNull = sqlite3_column_type(read, 2) == SQLITE_NULL
        let end = Date(timeIntervalSince1970: sqlite3_column_double(read, 2))
        let deviceID = sqlite3_column_type(read, 3) == SQLITE_NULL ? nil : text(read, 3)
        let running = sqlite3_column_int(read, 4) == 1
        sqlite3_finalize(read)
        guard !running, !endIsNull else { return -1 }

        // Pieces that survive. Sub-second slivers are dropped rather than kept as zero-length rows
        // that show up in Sessions as an empty block.
        var remaining: [(Date, Date)] = []
        if from > start, from.timeIntervalSince(start) >= 1 { remaining.append((start, min(from, end))) }
        if to < end, end.timeIntervalSince(to) >= 1 { remaining.append((max(to, start), end)) }

        try transaction {
            try recordTombstoneLocked(uid: try uidLocked(table: "intervals", id: id), kind: "interval")
            let del = try prepare("DELETE FROM intervals WHERE id = ?")
            defer { sqlite3_finalize(del) }
            sqlite3_bind_int64(del, 1, id)
            try step(del)
            // The device that RECORDED it, carried over — the piece is still that device's work, and
            // re-stamping it with this one would corrupt the attribution the metrics page shows.
            for (s, e) in remaining {
                try insertClosedIntervalLocked(projectID: projectID, start: s, end: e,
                                               deviceID: deviceID)
            }
        }
        return remaining.count
    }

    /// Apply `OverlapResolver`'s clips: tombstone each original and re-insert what survives under the
    /// DERIVED uid, so every device that computes the same clip writes the same row rather than each
    /// adding its own copy. Returns the clips that were applied.
    ///
    /// Idempotent by construction: once applied there is no overlap left, so a second call finds nothing.
    /// `upToRemovedSeconds` bounds how much a single clip may take off. The sub-second overlaps
    /// takeover's own back-dating leaves behind are safe to clean unattended; one that would remove
    /// twenty minutes is a judgement call about real recorded work and shouldn't be made by a merge.
    @discardableResult
    public func resolveClosedOverlaps(
        upToRemovedSeconds limit: TimeInterval = .infinity
    ) throws -> [OverlapResolver.Clip] {
        try resolveClosedOverlaps { clip, _ in clip.removedSeconds <= limit }
    }

    /// The same, with the choice of WHICH overlaps to settle made by `shouldResolve` — given each clip and
    /// every interval, so a rule can look at the other side of the overlap (see
    /// `OverlapResolver.isTakeoverRace`).
    @discardableResult
    public func resolveClosedOverlaps(
        where shouldResolve: (OverlapResolver.Clip, [Interval]) -> Bool
    ) throws -> [OverlapResolver.Clip] {
        let all = try intervals()
        var uids: [Int64: String] = [:]
        for (interval, uid) in try intervalsWithUIDs() { uids[interval.id] = uid }
        let clips = OverlapResolver.clips(all, uids: uids)
            .filter { shouldResolve($0, all) }
        guard !clips.isEmpty else { return [] }
        try transaction {
            for clip in clips {
                try recordTombstoneLocked(uid: clip.uid, kind: "interval")
                let del = try prepare("DELETE FROM intervals WHERE id = ?")
                defer { sqlite3_finalize(del) }
                sqlite3_bind_int64(del, 1, clip.id)
                try step(del)
                for piece in clip.keep {
                    let uid = clip.uid.map {
                        OverlapResolver.clippedUID(original: $0, piece: piece)
                    } ?? UUID().uuidString
                    let ins = try prepare("INSERT OR IGNORE INTO intervals (project_id, start_utc, end_utc, running, uid, device_id) VALUES (?, ?, ?, 0, ?, ?)")
                    defer { sqlite3_finalize(ins) }
                    sqlite3_bind_int64(ins, 1, clip.projectID)
                    sqlite3_bind_double(ins, 2, piece.start.timeIntervalSince1970)
                    sqlite3_bind_double(ins, 3, piece.end.timeIntervalSince1970)
                    bindText(ins, 4, uid)
                    // The device that RECORDED it, kept — re-stamping would corrupt the attribution the
                    // metrics page shows, the same reason `deleteIntervalSlice` carries it over.
                    if let d = clip.deviceID { bindText(ins, 5, d) } else { sqlite3_bind_null(ins, 5) }
                    try step(ins)
                }
            }
        }
        return clips
    }

    public func insertClosedInterval(projectID: Int64, start: Date, end: Date,
                                     deviceID: String? = nil) throws {
        try insertClosedIntervalLocked(projectID: projectID, start: start, end: end,
                                       deviceID: deviceID)
    }

    /// Same insert, callable from inside an existing transaction.
    private func insertClosedIntervalLocked(projectID: Int64, start: Date, end: Date,
                                     deviceID: String? = nil) throws {
        let stmt = try prepare("INSERT INTO intervals (project_id, start_utc, end_utc, running, uid, device_id) VALUES (?, ?, ?, 0, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, projectID)
        sqlite3_bind_double(stmt, 2, start.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 3, end.timeIntervalSince1970)
        bindText(stmt, 4, UUID().uuidString)
        if let d = deviceID ?? localDeviceID { bindText(stmt, 5, d) } else { sqlite3_bind_null(stmt, 5) }
        try step(stmt)
    }

    private func closeOpenIntervalLocked(at now: Date) throws {
        // Never before the row's own start. A takeover back-dates to the other device's SESSION start,
        // which can fall inside an earlier rolled block; closing the open row there would make it
        // negative. The earlier blocks' overlap is the merge's to settle (`OverlapResolver`).
        let stmt = try prepare("UPDATE intervals SET end_utc = MAX(?, start_utc), running = 0 WHERE running = 1")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970)
        try step(stmt)
    }

    // MARK: - Interval reads

    /// All intervals overlapping [from, to], plus any open interval. `to` defaults to distant future.
    /// Used by the Swift-side aggregation/clipping in `Aggregations`.
    public func intervals(from: Date? = nil, to: Date? = nil) throws -> [Interval] {
        var clauses: [String] = []
        if from != nil { clauses.append("(end_utc IS NULL OR end_utc > ?)") }
        if to != nil { clauses.append("start_utc < ?") }
        let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = "SELECT id, project_id, start_utc, end_utc, device_id FROM intervals \(whereClause) ORDER BY start_utc ASC"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        var idx: Int32 = 1
        if let from { sqlite3_bind_double(stmt, idx, from.timeIntervalSince1970); idx += 1 }
        if let to { sqlite3_bind_double(stmt, idx, to.timeIntervalSince1970); idx += 1 }

        var rows: [Interval] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let end: Date? = sqlite3_column_type(stmt, 3) == SQLITE_NULL
                ? nil
                : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            rows.append(Interval(
                id: sqlite3_column_int64(stmt, 0),
                projectID: sqlite3_column_int64(stmt, 1),
                start: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                end: end,
                deviceID: sqlite3_column_type(stmt, 4) == SQLITE_NULL
                    ? nil : String(cString: sqlite3_column_text(stmt, 4))
            ))
        }
        return rows
    }

    /// Correct the device on an interval we already hold, keyed by uid. Returns true if it changed.
    ///
    /// Needed because attribution was backfilled to "the local device" for every pre-existing row,
    /// which is right for rows this device recorded but wrong for ones it had already merged from a
    /// peer. Only the originating device knows the truth, and it says so in its payload — so the
    /// next sync repairs the guess.
    @discardableResult
    public func reattributeInterval(uid: String, deviceID: String) throws -> Bool {
        let stmt = try prepare("UPDATE intervals SET device_id = ? WHERE uid = ? AND device_id IS NOT ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, deviceID)
        bindText(stmt, 2, uid)
        bindText(stmt, 3, deviceID)
        try step(stmt)
        return sqlite3_changes(db) > 0
    }

    // MARK: - Device labels

    /// Remember a device's human-facing name so historical intervals stay attributable after that
    /// device goes offline. Called whenever a peer publishes.
    public func rememberDevice(id: String, label: String?, lastSeen: Date = Date()) throws {
        // COALESCE keeps a previously-known label when a payload arrives without one, rather than
        // blanking the name of a device the user already named.
        let sql = "INSERT INTO devices (device_id, label, last_seen) VALUES (?, ?, ?) "
            + "ON CONFLICT(device_id) DO UPDATE SET "
            + "label = COALESCE(excluded.label, devices.label), "
            + "last_seen = MAX(excluded.last_seen, devices.last_seen)"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        if let label, !label.isEmpty { bindText(stmt, 2, label) } else { sqlite3_bind_null(stmt, 2) }
        sqlite3_bind_double(stmt, 3, lastSeen.timeIntervalSince1970)
        try step(stmt)
    }

    /// device_id -> label for every device ever seen. Devices with no label are absent.
    public func deviceLabels() throws -> [String: String] {
        let stmt = try prepare("SELECT device_id, label FROM devices WHERE label IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var map: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            map[String(cString: sqlite3_column_text(stmt, 0))] = String(cString: sqlite3_column_text(stmt, 1))
        }
        return map
    }

    /// Remove tag links and targets belonging to a subject that's being deleted.
    ///
    /// Without this a deleted project left its target behind, and a target whose subject no longer
    /// resolves is dropped from the UI — so it looked like the budget had vanished while the row was
    /// still in the database, unreachable and un-editable.
    private func detachSubjectLocked(_ subject: TargetSubject) throws {
        for (table, kind) in [("tag_links", "tag_link"), ("targets", "target")] {
            let sql = "SELECT uid FROM \(table) WHERE subject_kind = '\(subject.kind)' "
                + "AND subject_id = \(subject.id) AND uid IS NOT NULL"
            for uid in try scalarTexts(sql) { try recordTombstoneLocked(uid: uid, kind: kind) }
        }
        for sql in ["DELETE FROM tag_links WHERE subject_kind = ? AND subject_id = ?",
                    "DELETE FROM targets WHERE subject_kind = ? AND subject_id = ?"] {
            let stmt = try prepare(sql)
            bindText(stmt, 1, subject.kind)
            sqlite3_bind_int64(stmt, 2, subject.id)
            try step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    // MARK: - Tags

    /// All tags, in sort order.
    public func listTags() throws -> [Tag] {
        let stmt = try prepare("SELECT id, name, color_hex, sort_order FROM tags ORDER BY sort_order, name COLLATE NOCASE")
        defer { sqlite3_finalize(stmt) }
        var out: [Tag] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Tag(id: sqlite3_column_int64(stmt, 0), name: text(stmt, 1),
                           colorHex: text(stmt, 2), sortOrder: Int(sqlite3_column_int(stmt, 3))))
        }
        return out
    }

    public func tag(named name: String) throws -> Tag? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let stmt = try prepare("SELECT id FROM tags WHERE name = ? COLLATE NOCASE LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, trimmed)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let id = sqlite3_column_int64(stmt, 0)
        return try listTags().first { $0.id == id }
    }

    /// Create a tag, or return the existing one with that name. Reuse rather than duplicate, for the
    /// same reason projects do it: two tags called "office" would silently split their totals.
    @discardableResult
    public func upsertTag(name: String, colorHex: String) throws -> Int64 {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if let existing = try tag(named: trimmed) { return existing.id }
        let stmt = try prepare("INSERT INTO tags (name, color_hex, sort_order, uid, updated_at) VALUES (?, ?, (SELECT COALESCE(MAX(sort_order), -1) + 1 FROM tags), ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, trimmed)
        bindText(stmt, 2, colorHex)
        bindText(stmt, 3, UUID().uuidString)
        sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        try step(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    public func renameTag(id: Int64, name: String) throws {
        let stmt = try prepare("UPDATE tags SET name = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name.trimmingCharacters(in: .whitespaces))
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    public func setTagColor(id: Int64, colorHex: String) throws {
        let stmt = try prepare("UPDATE tags SET color_hex = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, colorHex)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    /// Delete a tag, its links and any target pointing at it.
    ///
    /// Links and targets go first: `tag_links.tag_id` references `tags(id)` and foreign keys are ON,
    /// so removing the tag first would throw — the same trap that broke a remote group delete.
    public func deleteTag(id: Int64) throws {
        try transaction {
            // Tombstone before deleting — afterwards the uids are gone and the peer's copy would
            // simply come back on the next merge.
            try recordTombstoneLocked(uid: try uidLocked(table: "tags", id: id), kind: "tag")
            for uid in try scalarTexts("SELECT uid FROM tag_links WHERE tag_id = \(id) AND uid IS NOT NULL") {
                try recordTombstoneLocked(uid: uid, kind: "tag_link")
            }
            for uid in try scalarTexts("SELECT uid FROM targets WHERE subject_kind = 'tag' AND subject_id = \(id) AND uid IS NOT NULL") {
                try recordTombstoneLocked(uid: uid, kind: "target")
            }
            for (sql, bindTag) in [("DELETE FROM tag_links WHERE tag_id = ?", true),
                                   ("DELETE FROM targets WHERE subject_kind = 'tag' AND subject_id = ?", true),
                                   ("DELETE FROM tags WHERE id = ?", true)] {
                _ = bindTag
                let stmt = try prepare(sql)
                sqlite3_bind_int64(stmt, 1, id)
                try step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    // MARK: - Tag links

    /// Attach a tag to a task or project. Idempotent — re-tagging can't pile up duplicate rows.
    public func addTag(_ tagID: Int64, to subject: TargetSubject) throws {
        let stmt = try prepare("INSERT OR IGNORE INTO tag_links (tag_id, subject_kind, subject_id, uid, updated_at) VALUES (?, ?, ?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, tagID)
        bindText(stmt, 2, subject.kind)
        sqlite3_bind_int64(stmt, 3, subject.id)
        bindText(stmt, 4, UUID().uuidString)
        sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
        try step(stmt)
    }

    public func removeTag(_ tagID: Int64, from subject: TargetSubject) throws {
        try transaction {
            let sql = "SELECT uid FROM tag_links WHERE tag_id = \(tagID) AND "
                + "subject_kind = '\(subject.kind)' AND subject_id = \(subject.id) AND uid IS NOT NULL"
            for uid in try scalarTexts(sql) { try recordTombstoneLocked(uid: uid, kind: "tag_link") }
            let stmt = try prepare("DELETE FROM tag_links WHERE tag_id = ? AND subject_kind = ? AND subject_id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, tagID)
            bindText(stmt, 2, subject.kind)
            sqlite3_bind_int64(stmt, 3, subject.id)
            try step(stmt)
        }
    }

    /// Tag ids directly attached to a subject (no inheritance).
    public func tagIDs(for subject: TargetSubject) throws -> [Int64] {
        let stmt = try prepare("SELECT tag_id FROM tag_links WHERE subject_kind = ? AND subject_id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, subject.kind)
        sqlite3_bind_int64(stmt, 2, subject.id)
        var out: [Int64] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(sqlite3_column_int64(stmt, 0)) }
        return out
    }

    /// Effective tags per TASK id, including those inherited from the task's project.
    ///
    /// One query rather than per-task lookups: this feeds the metrics breakdown, which would
    /// otherwise issue a query per task on every recompute.
    /// Tags attached to each task ITSELF, without the ones it inherits from its project.
    ///
    /// The inherited ones are `effectiveTagIDsByTask`'s job. This exists for the UI, which shows a
    /// task's own tags on its row and leaves the inherited ones to the project header above it.
    public func directTagIDsByTask() throws -> [Int64: Set<Int64>] {
        let stmt = try prepare("SELECT subject_id, tag_id FROM tag_links WHERE subject_kind = 'task'")
        defer { sqlite3_finalize(stmt) }
        var out: [Int64: Set<Int64>] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            out[sqlite3_column_int64(stmt, 0), default: []].insert(sqlite3_column_int64(stmt, 1))
        }
        return out
    }

    public func effectiveTagIDsByTask() throws -> [Int64: Set<Int64>] {
        var out: [Int64: Set<Int64>] = [:]
        // Directly tagged tasks.
        let direct = try prepare("SELECT subject_id, tag_id FROM tag_links WHERE subject_kind = 'task'")
        while sqlite3_step(direct) == SQLITE_ROW {
            out[sqlite3_column_int64(direct, 0), default: []].insert(sqlite3_column_int64(direct, 1))
        }
        sqlite3_finalize(direct)
        // Inherited from the task's project.
        let inherited = try prepare("""
            SELECT p.id, l.tag_id FROM projects p
            JOIN tag_links l ON l.subject_kind = 'project' AND l.subject_id = p.task_project_id
            """)
        while sqlite3_step(inherited) == SQLITE_ROW {
            out[sqlite3_column_int64(inherited, 0), default: []].insert(sqlite3_column_int64(inherited, 1))
        }
        sqlite3_finalize(inherited)
        return out
    }

    // MARK: - Targets

    /// Allocations. LIVE ones by default — a retired allocation shouldn't reappear in the section
    /// that asks "am I on track", only in history.
    public func listTargets(includeCompleted: Bool = false) throws -> [Target] {
        let sql = "SELECT id, subject_kind, subject_id, seconds, direction, period, "
            + "COALESCE(created_at, 0), completed_at, COALESCE(sort_order, id), "
            + "COALESCE(weekdays, 127), COALESCE(shape_kind, 0), COALESCE(shape_min, 0), "
            + "COALESCE(shape_count, 0), starts_on, ends_on, COALESCE(interval_count, 1), chosen_dates FROM targets"
            + (includeCompleted ? "" : " WHERE completed_at IS NULL")
            + " ORDER BY COALESCE(sort_order, id)"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var out: [Target] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let subject = TargetSubject(kind: text(stmt, 1), id: sqlite3_column_int64(stmt, 2)),
                  let direction = Target.Direction(rawValue: text(stmt, 4)),
                  let period = Target.Period(rawValue: text(stmt, 5)) else { continue }
            out.append(Target(id: sqlite3_column_int64(stmt, 0), subject: subject,
                              seconds: sqlite3_column_double(stmt, 3),
                              direction: direction, period: period,
                              createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
                              completedAt: sqlite3_column_type(stmt, 7) == SQLITE_NULL
                                  ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)),
                              sortOrder: Int(sqlite3_column_int(stmt, 8)),
                              weekdays: Weekdays(rawValue: Int(sqlite3_column_int(stmt, 9))),
                              shape: TargetShape(kindRaw: Int(sqlite3_column_int(stmt, 10)),
                                                 minSeconds: sqlite3_column_double(stmt, 11),
                                                 count: Int(sqlite3_column_int(stmt, 12))),
                              startsOn: sqlite3_column_type(stmt, 13) == SQLITE_NULL
                                  ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 13)),
                              endsOn: sqlite3_column_type(stmt, 14) == SQLITE_NULL
                                  ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 14)),
                              interval: Int(sqlite3_column_int(stmt, 15)),
                              dates: Self.parseDates(text(stmt, 16))))
        }
        return out
    }

    /// Move an allocation up or down among the LIVE ones by swapping with its neighbour.
    ///
    /// A swap rather than renumbering the whole list: one UPDATE pair per move, and it can't drift
    /// out of step with what's on screen.
    public func moveTarget(id: Int64, up: Bool) throws {
        let live = try listTargets()
        guard let i = live.firstIndex(where: { $0.id == id }) else { return }
        let j = up ? i - 1 : i + 1
        guard live.indices.contains(j) else { return }
        try transaction {
            for (target, order) in [(live[i], live[j].sortOrder), (live[j], live[i].sortOrder)] {
                let stmt = try prepare("UPDATE targets SET sort_order = ?, updated_at = ? WHERE id = ?")
                sqlite3_bind_int(stmt, 1, Int32(order))
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 3, target.id)
                try step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    /// Persist an explicit order for the live allocations, by position in `orderedIDs`.
    ///
    /// Used by drag-and-drop, where a row can land anywhere — `moveTarget` only swaps neighbours,
    /// which can't express "moved to the top".
    public func reorderTargets(_ orderedIDs: [Int64]) throws {
        try transaction {
            for (index, id) in orderedIDs.enumerated() {
                let stmt = try prepare("UPDATE targets SET sort_order = ?, updated_at = ? WHERE id = ?")
                sqlite3_bind_int(stmt, 1, Int32(index))
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 3, id)
                try step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    /// Retire an allocation, or bring it back. Never deletes: the point is to keep it for history.
    public func setTargetCompleted(id: Int64, completed: Bool, at when: Date = Date()) throws {
        let stmt = try prepare("UPDATE targets SET completed_at = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        if completed { sqlite3_bind_double(stmt, 1, when.timeIntervalSince1970) }
        else { sqlite3_bind_null(stmt, 1) }
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    /// Create or replace the target for a subject. Exactly one per subject: changing the amount,
    /// direction OR period edits that single row rather than adding another.
    @discardableResult
    public func setTarget(subject: TargetSubject, seconds: TimeInterval,
                          direction: Target.Direction, period: Target.Period,
                          weekdays: Weekdays = .all,
                          shape: TargetShape = .flexible,
                          startsOn: Date? = nil, endsOn: Date? = nil,
                          interval: Int = 1, dates: [Date] = []) throws -> Int64 {
        // The conflict target names the partial index's predicate too, so this upserts against the
        // LIVE allocation and a retired one for the same subject is left alone.
        let sql = "INSERT INTO targets (subject_kind, subject_id, seconds, direction, period, uid, updated_at, created_at, weekdays, shape_kind, shape_min, shape_count, starts_on, ends_on, interval_count, chosen_dates, sort_order) "
            + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, (SELECT COALESCE(MAX(sort_order), 0) + 1 FROM targets)) "
            + "ON CONFLICT(subject_kind, subject_id) WHERE completed_at IS NULL DO UPDATE SET "
            + "seconds = excluded.seconds, direction = excluded.direction, "
            + "period = excluded.period, weekdays = excluded.weekdays, "
            + "shape_kind = excluded.shape_kind, shape_min = excluded.shape_min, "
            + "shape_count = excluded.shape_count, starts_on = excluded.starts_on, "
            + "ends_on = excluded.ends_on, interval_count = excluded.interval_count, "
            + "chosen_dates = excluded.chosen_dates, "
            + "updated_at = excluded.updated_at"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, subject.kind)
        sqlite3_bind_int64(stmt, 2, subject.id)
        sqlite3_bind_double(stmt, 3, seconds)
        bindText(stmt, 4, direction.rawValue)
        bindText(stmt, 5, period.rawValue)
        bindText(stmt, 6, UUID().uuidString)
        sqlite3_bind_double(stmt, 7, Date().timeIntervalSince1970)
        sqlite3_bind_double(stmt, 8, Date().timeIntervalSince1970)
        sqlite3_bind_int(stmt, 9, Int32(weekdays.rawValue))
        sqlite3_bind_int(stmt, 10, Int32(shape.kindRaw))
        sqlite3_bind_double(stmt, 11, shape.minSeconds)
        sqlite3_bind_int(stmt, 12, Int32(shape.count))
        // Stored at local start-of-day, so a window means the same days whatever hour it was set at.
        if let startsOn { sqlite3_bind_double(stmt, 13, Calendar.current.startOfDay(for: startsOn).timeIntervalSince1970) }
        if let endsOn { sqlite3_bind_double(stmt, 14, Calendar.current.startOfDay(for: endsOn).timeIntervalSince1970) }
        sqlite3_bind_int(stmt, 15, Int32(max(1, interval)))
        if let encoded = Self.encodeDates(dates) { bindText(stmt, 16, encoded) }
        else { sqlite3_bind_null(stmt, 16) }
        try step(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    /// Change only the shape, leaving the amount, period and days alone.
    public func setTargetShape(id: Int64, _ shape: TargetShape) throws {
        let stmt = try prepare("UPDATE targets SET shape_kind = ?, shape_min = ?, shape_count = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(shape.kindRaw))
        sqlite3_bind_double(stmt, 2, shape.minSeconds)
        sqlite3_bind_int(stmt, 3, Int32(shape.count))
        sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 5, id)
        try step(stmt)
    }

    /// Change only the days, leaving the amount and period alone — that's what the bubbles do.
    public func setTargetWeekdays(id: Int64, _ weekdays: Weekdays) throws {
        let stmt = try prepare("UPDATE targets SET weekdays = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(weekdays.rawValue))
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    public func deleteTarget(id: Int64) throws {
        try transaction {
            try recordTombstoneLocked(uid: try uidLocked(table: "targets", id: id), kind: "target")
            let stmt = try prepare("DELETE FROM targets WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            try step(stmt)
        }
    }

    // MARK: - Tag / target merge primitives

    /// The table a subject kind lives in, so a uid can be resolved to a local id.
    public static func table(forSubjectKind kind: String) -> String? {
        switch kind {
        case "task": return "projects"
        case "project": return "task_projects"
        case "tag": return "tags"
        default: return nil
        }
    }

    /// Insert a tag from another device PRESERVING its uid, so both sides share one identity.
    @discardableResult
    public func insertRemoteTag(uid: String, name: String, colorHex: String, sortOrder: Int,
                                updatedAt: TimeInterval) throws -> Int64 {
        let stmt = try prepare("INSERT INTO tags (name, color_hex, sort_order, uid, updated_at) VALUES (?, ?, ?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name)
        bindText(stmt, 2, colorHex)
        sqlite3_bind_int(stmt, 3, Int32(sortOrder))
        bindText(stmt, 4, uid)
        sqlite3_bind_double(stmt, 5, updatedAt)
        try step(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    /// Apply a remote tag edit if it's newer (last-write-wins on `updated_at`).
    @discardableResult
    public func applyRemoteTagEdit(uid: String, name: String, colorHex: String, sortOrder: Int,
                                   remoteUpdatedAt: TimeInterval) throws -> Bool {
        guard let id = try localID(table: "tags", uid: uid) else { return false }
        guard remoteUpdatedAt > (try updatedAt(table: "tags", id: id) ?? 0) else { return false }
        let stmt = try prepare("UPDATE tags SET name = ?, color_hex = ?, sort_order = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name)
        bindText(stmt, 2, colorHex)
        sqlite3_bind_int(stmt, 3, Int32(sortOrder))
        sqlite3_bind_double(stmt, 4, remoteUpdatedAt)
        sqlite3_bind_int64(stmt, 5, id)
        try step(stmt)
        return true
    }

    /// Adopt a remote uid for a tag matched by NAME, so the two devices converge on one identity —
    /// otherwise later renames arrive as brand-new tags. Same rule projects already use.
    public func adoptTagUID(id: Int64, uid: String) throws {
        let stmt = try prepare("UPDATE tags SET uid = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, uid)
        sqlite3_bind_int64(stmt, 2, id)
        try step(stmt)
    }

    /// Insert a tag link from another device, preserving its uid. Idempotent on (tag, subject).
    public func insertRemoteTagLink(uid: String, tagID: Int64, subject: TargetSubject,
                                    updatedAt: TimeInterval) throws {
        let stmt = try prepare("INSERT OR IGNORE INTO tag_links (tag_id, subject_kind, subject_id, uid, updated_at) VALUES (?, ?, ?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, tagID)
        bindText(stmt, 2, subject.kind)
        sqlite3_bind_int64(stmt, 3, subject.id)
        bindText(stmt, 4, uid)
        sqlite3_bind_double(stmt, 5, updatedAt)
        try step(stmt)
    }

    /// Apply a remote budget: insert, or overwrite ours when the remote is newer.
    ///
    /// Keyed on the SUBJECT, not the uid — there's one budget per subject, so two devices that each
    /// created one for the same tag are describing the same thing and must converge rather than
    /// fight the unique index.
    @discardableResult
    public func applyRemoteTarget(uid: String, subject: TargetSubject, seconds: TimeInterval,
                                  direction: Target.Direction, period: Target.Period,
                                  remoteUpdatedAt: TimeInterval,
                                  createdAt: TimeInterval? = nil,
                                  completedAt: TimeInterval? = nil,
                                  weekdays: Int? = nil,
                                  shapeKind: Int? = nil, shapeMin: TimeInterval? = nil,
                                  shapeCount: Int? = nil,
                                  startsOn: TimeInterval? = nil,
                                  endsOn: TimeInterval? = nil,
                                  interval: Int? = nil,
                                  chosenDates: String? = nil) throws -> Bool {
        // By UID first — that's the row's identity. Matching on the subject alone broke as soon as
        // the done state existed: a REOPENED allocation has no live row for its subject here, so the
        // subject lookup missed and the insert collided with the uid we already held.
        var mineID: Int64?
        var mineUpdated: Double = 0
        let byUID = try prepare("SELECT id, COALESCE(updated_at, 0) FROM targets WHERE uid = ? LIMIT 1")
        bindText(byUID, 1, uid)
        if sqlite3_step(byUID) == SQLITE_ROW {
            mineID = sqlite3_column_int64(byUID, 0)
            mineUpdated = sqlite3_column_double(byUID, 1)
        }
        sqlite3_finalize(byUID)

        if mineID == nil {
            // No row with that uid: fall back to the LIVE allocation for this subject, which is the
            // convergence case — two devices each set one up independently, so they're the same
            // intention under different uids.
            let bySubject = try prepare("SELECT id, COALESCE(updated_at, 0) FROM targets WHERE subject_kind = ? AND subject_id = ? AND completed_at IS NULL LIMIT 1")
            bindText(bySubject, 1, subject.kind)
            sqlite3_bind_int64(bySubject, 2, subject.id)
            if sqlite3_step(bySubject) == SQLITE_ROW {
                mineID = sqlite3_column_int64(bySubject, 0)
                mineUpdated = sqlite3_column_double(bySubject, 1)
            }
            sqlite3_finalize(bySubject)
        }

        if let mineID {
            guard remoteUpdatedAt > mineUpdated else { return false }
            // `COALESCE(?, weekdays, 127)`: a peer that doesn't SEND the column has no opinion about
            // it, which is different from saying "every day". Writing 127 on its behalf meant one
            // edit from a device on an older build silently reset a Monday-to-Friday allocation to
            // all seven — losing a setting that device couldn't even see, purely by being the most
            // recent writer.
            // Shape columns use COALESCE for the same reason `weekdays` does: a peer that doesn't
            // send them has no opinion, and writing the default on its behalf would let a device that
            // can't display shapes destroy one just by editing the amount.
            let stmt = try prepare("UPDATE targets SET seconds = ?, direction = ?, period = ?, uid = ?, updated_at = ?, completed_at = ?, weekdays = COALESCE(?, weekdays, 127), shape_kind = COALESCE(?, shape_kind, 0), shape_min = COALESCE(?, shape_min, 0), shape_count = COALESCE(?, shape_count, 0), starts_on = COALESCE(?, starts_on), ends_on = COALESCE(?, ends_on), interval_count = COALESCE(?, interval_count, 1), chosen_dates = COALESCE(?, chosen_dates) WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, seconds)
            bindText(stmt, 2, direction.rawValue)
            bindText(stmt, 3, period.rawValue)
            bindText(stmt, 4, uid)
            sqlite3_bind_double(stmt, 5, remoteUpdatedAt)
            if let completedAt { sqlite3_bind_double(stmt, 6, completedAt) }
            else { sqlite3_bind_null(stmt, 6) }
            if let weekdays { sqlite3_bind_int(stmt, 7, Int32(weekdays)) }
            else { sqlite3_bind_null(stmt, 7) }
            if let shapeKind { sqlite3_bind_int(stmt, 8, Int32(shapeKind)) }
            else { sqlite3_bind_null(stmt, 8) }
            if let shapeMin { sqlite3_bind_double(stmt, 9, shapeMin) }
            else { sqlite3_bind_null(stmt, 9) }
            if let shapeCount { sqlite3_bind_int(stmt, 10, Int32(shapeCount)) }
            else { sqlite3_bind_null(stmt, 10) }
            // `COALESCE(?, starts_on)` with no default: absent leaves whatever is here, and there is no
            // "every day"-style fallback to write on a silent peer's behalf — unbounded IS null.
            if let startsOn { sqlite3_bind_double(stmt, 11, startsOn) }
            else { sqlite3_bind_null(stmt, 11) }
            if let endsOn { sqlite3_bind_double(stmt, 12, endsOn) }
            else { sqlite3_bind_null(stmt, 12) }
            if let interval { sqlite3_bind_int(stmt, 13, Int32(max(1, interval))) }
            else { sqlite3_bind_null(stmt, 13) }
            if let chosenDates { bindText(stmt, 14, chosenDates) }
            else { sqlite3_bind_null(stmt, 14) }
            sqlite3_bind_int64(stmt, 15, mineID)
            try step(stmt)
            return true
        }
        let stmt = try prepare("INSERT INTO targets (subject_kind, subject_id, seconds, direction, period, uid, updated_at, created_at, completed_at, weekdays, shape_kind, shape_min, shape_count, starts_on, ends_on, interval_count, chosen_dates) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, subject.kind)
        sqlite3_bind_int64(stmt, 2, subject.id)
        sqlite3_bind_double(stmt, 3, seconds)
        bindText(stmt, 4, direction.rawValue)
        bindText(stmt, 5, period.rawValue)
        bindText(stmt, 6, uid)
        sqlite3_bind_double(stmt, 7, remoteUpdatedAt)
        // Fall back to the sender's update time when it predates created_at — better than "now",
        // which would restart the history of an allocation that has been running for weeks.
        sqlite3_bind_double(stmt, 8, createdAt ?? remoteUpdatedAt)
        if let completedAt { sqlite3_bind_double(stmt, 9, completedAt) }
        else { sqlite3_bind_null(stmt, 9) }
        sqlite3_bind_int(stmt, 10, Int32(weekdays ?? Weekdays.all.rawValue))
        sqlite3_bind_int(stmt, 11, Int32(shapeKind ?? 0))
        sqlite3_bind_double(stmt, 12, shapeMin ?? 0)
        sqlite3_bind_int(stmt, 13, Int32(shapeCount ?? 0))
        if let startsOn { sqlite3_bind_double(stmt, 14, startsOn) }
        else { sqlite3_bind_null(stmt, 14) }
        if let endsOn { sqlite3_bind_double(stmt, 15, endsOn) }
        else { sqlite3_bind_null(stmt, 15) }
        sqlite3_bind_int(stmt, 16, Int32(max(1, interval ?? 1)))
        if let chosenDates { bindText(stmt, 17, chosenDates) } else { sqlite3_bind_null(stmt, 17) }
        try step(stmt)
        return true
    }

    /// Tag links with their uids and both ends resolved to uids — the export half.
    public func tagLinksForExport() throws -> [(uid: String, tagUID: String, subjectKind: String,
                                                subjectUID: String, updatedAt: TimeInterval)] {
        let sql = "SELECT l.uid, t.uid, l.subject_kind, l.subject_id, COALESCE(l.updated_at, 0) "
            + "FROM tag_links l JOIN tags t ON t.id = l.tag_id "
            + "WHERE l.uid IS NOT NULL AND t.uid IS NOT NULL"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var out: [(String, String, String, String, TimeInterval)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let kind = text(stmt, 2)
            guard let table = Self.table(forSubjectKind: kind),
                  let subjectUID = try uidLocked(table: table, id: sqlite3_column_int64(stmt, 3))
            else { continue }   // subject has no uid yet: it'll travel on a later sync
            out.append((text(stmt, 0), text(stmt, 1), kind, subjectUID,
                        sqlite3_column_double(stmt, 4)))
        }
        return out
    }

    /// Budgets with their subject resolved to a uid — the export half.
    public func targetsForExport() throws -> [(uid: String, subjectKind: String, subjectUID: String,
                                               seconds: TimeInterval, direction: String,
                                               period: String, updatedAt: TimeInterval,
                                               createdAt: TimeInterval, completedAt: TimeInterval?,
                                               weekdays: Int, shapeKind: Int, shapeMin: TimeInterval,
                                               shapeCount: Int,
                                               startsOn: TimeInterval?, endsOn: TimeInterval?,
                                               interval: Int, chosenDates: String?)] {
        // Completed ones travel too: history is the point of keeping them, so a peer must learn both
        // that an allocation ended and when.
        let stmt = try prepare("SELECT uid, subject_kind, subject_id, seconds, direction, period, COALESCE(updated_at, 0), COALESCE(created_at, 0), completed_at, COALESCE(weekdays, 127), COALESCE(shape_kind, 0), COALESCE(shape_min, 0), COALESCE(shape_count, 0), starts_on, ends_on, COALESCE(interval_count, 1), chosen_dates FROM targets WHERE uid IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var out: [(String, String, String, TimeInterval, String, String, TimeInterval,
                   TimeInterval, TimeInterval?, Int, Int, TimeInterval, Int,
                   TimeInterval?, TimeInterval?, Int, String?)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let kind = text(stmt, 1)
            guard let table = Self.table(forSubjectKind: kind),
                  let subjectUID = try uidLocked(table: table, id: sqlite3_column_int64(stmt, 2))
            else { continue }
            out.append((text(stmt, 0), kind, subjectUID, sqlite3_column_double(stmt, 3),
                        text(stmt, 4), text(stmt, 5), sqlite3_column_double(stmt, 6),
                        sqlite3_column_double(stmt, 7),
                        sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 8),
                        Int(sqlite3_column_int(stmt, 9)), Int(sqlite3_column_int(stmt, 10)),
                        sqlite3_column_double(stmt, 11), Int(sqlite3_column_int(stmt, 12)),
                        sqlite3_column_type(stmt, 13) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 13),
                        sqlite3_column_type(stmt, 14) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 14),
                        Int(sqlite3_column_int(stmt, 15)),
                        sqlite3_column_type(stmt, 16) == SQLITE_NULL ? nil : text(stmt, 16)))
        }
        return out
    }

    /// Tags with their uids — the export half.
    public func tagsWithUIDs() throws -> [(tag: Tag, uid: String, updatedAt: TimeInterval)] {
        let stmt = try prepare("SELECT id, name, color_hex, sort_order, uid, COALESCE(updated_at, 0) FROM tags WHERE uid IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var out: [(Tag, String, TimeInterval)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let tag = Tag(id: sqlite3_column_int64(stmt, 0), name: text(stmt, 1),
                          colorHex: text(stmt, 2), sortOrder: Int(sqlite3_column_int(stmt, 3)))
            out.append((tag, text(stmt, 4), sqlite3_column_double(stmt, 5)))
        }
        return out
    }

    /// Every device this database knows about, in display order. One source for the timeline's
    /// lanes and the sync panel's list.
    public func deviceOrder() throws -> [String] {
        var known = try deviceLabels().map { (id: $0.key, label: Optional($0.value)) }
        if let localDeviceID, !known.contains(where: { $0.id == localDeviceID }) {
            known.append((id: localDeviceID, label: nil))
        }
        return DeviceOrder.sorted(known)
    }

    // MARK: - Feedback

    /// Newest first — a note list is read from the top.
    public func listFeedback(includeResolved: Bool = true) throws -> [Feedback] {
        let sql = "SELECT id, text, device_id, created_at, resolved_at, platform, COALESCE(seq, id) FROM feedback"
            + (includeResolved ? "" : " WHERE resolved_at IS NULL")
            + " ORDER BY created_at DESC"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var out: [Feedback] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Feedback(
                id: sqlite3_column_int64(stmt, 0),
                text: text(stmt, 1),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
                deviceID: sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : text(stmt, 2),
                resolvedAt: sqlite3_column_type(stmt, 4) == SQLITE_NULL
                    ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)),
                platform: sqlite3_column_type(stmt, 5) == SQLITE_NULL
                    ? nil : FeedbackPlatform(rawValue: text(stmt, 5)),
                seq: sqlite3_column_int64(stmt, 6)))
        }
        return out
    }

    /// Record a note. Stamped with the local device so "where was I" is answerable later.
    @discardableResult
    public func addFeedback(_ body: String, platform: FeedbackPlatform? = nil,
                            at when: Date = Date()) throws -> Int64? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let stmt = try prepare("""
            INSERT INTO feedback (text, device_id, created_at, uid, updated_at, platform, seq)
            VALUES (?, ?, ?, ?, ?, ?, (SELECT COALESCE(MAX(seq), 0) + 1 FROM feedback))
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, trimmed)
        if let localDeviceID { bindText(stmt, 2, localDeviceID) } else { sqlite3_bind_null(stmt, 2) }
        sqlite3_bind_double(stmt, 3, when.timeIntervalSince1970)
        bindText(stmt, 4, UUID().uuidString)
        sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
        if let platform { bindText(stmt, 6, platform.rawValue) } else { sqlite3_bind_null(stmt, 6) }
        try step(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    /// Reword a note. Bumps `updated_at`, so the edit wins over a peer's older copy.
    public func updateFeedback(id: Int64, text body: String) throws {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }   // clearing it would silently destroy the note
        let stmt = try prepare("UPDATE feedback SET text = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, trimmed)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    /// Retag a note. Separate from `updateFeedback` because the tag is edited by clicking a pill,
    /// with no text change to commit — and passing nil is a real value here (untagged), which an
    /// optional argument on the reword call couldn't express.
    public func setFeedbackPlatform(id: Int64, _ platform: FeedbackPlatform?) throws {
        let stmt = try prepare("UPDATE feedback SET platform = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        if let platform { bindText(stmt, 1, platform.rawValue) } else { sqlite3_bind_null(stmt, 1) }
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    public func setFeedbackResolved(id: Int64, resolved: Bool, at when: Date = Date()) throws {
        let stmt = try prepare("UPDATE feedback SET resolved_at = ?, updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        if resolved { sqlite3_bind_double(stmt, 1, when.timeIntervalSince1970) }
        else { sqlite3_bind_null(stmt, 1) }
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    /// Really delete one — for a note written by mistake. Tombstoned, or the peer re-adds it.
    public func deleteFeedback(id: Int64) throws {
        // Its images go too, tombstoned individually — otherwise they'd sit in the manifest
        // pointing at a note that no longer exists, and a peer would keep re-fetching their bytes.
        let noteUID = try uidLocked(table: "feedback", id: id)
        let orphans = try noteUID.map { uid in
            try attachmentsByFeedbackUID()[uid] ?? []
        } ?? []
        for a in orphans { try deleteAttachment(id: a.id) }
        try transaction {
            try recordTombstoneLocked(uid: noteUID, kind: "feedback")
            let stmt = try prepare("DELETE FROM feedback WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            try step(stmt)
        }
    }

    /// The export half: notes with their uids.
    public func feedbackForExport() throws -> [(uid: String, text: String, deviceID: String?,
                                                createdAt: TimeInterval, resolvedAt: TimeInterval?,
                                                updatedAt: TimeInterval, platform: String?,
                                                seq: Int64)] {
        let stmt = try prepare("SELECT uid, text, device_id, created_at, resolved_at, COALESCE(updated_at, 0), platform, COALESCE(seq, id) FROM feedback WHERE uid IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var out: [(String, String, String?, TimeInterval, TimeInterval?, TimeInterval, String?, Int64)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((text(stmt, 0), text(stmt, 1),
                        sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : text(stmt, 2),
                        sqlite3_column_double(stmt, 3),
                        sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 4),
                        sqlite3_column_double(stmt, 5),
                        sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : text(stmt, 6),
                        sqlite3_column_int64(stmt, 7)))
        }
        return out
    }

    /// Insert or update a note from a peer, keyed on its uid, newest write winning.
    @discardableResult
    public func applyRemoteFeedback(uid: String, text body: String, deviceID: String?,
                                    createdAt: TimeInterval, resolvedAt: TimeInterval?,
                                    remoteUpdatedAt: TimeInterval,
                                    platform: String? = nil,
                                    seq: Int64? = nil) throws -> Bool {
        if let id = try localID(table: "feedback", uid: uid) {
            guard remoteUpdatedAt > (try updatedAt(table: "feedback", id: id) ?? 0) else { return false }
            // The tag rides the same LWW as the text: retagging a note on the phone has to land
            // here, and an older peer that doesn't send the column would otherwise clear it.
            // The number is NOT overwritten on an edit: it's an identity, not a field. Rewording a
            // note somewhere else must not renumber it, or every reference to it goes stale.
            let stmt = try prepare("UPDATE feedback SET text = ?, resolved_at = ?, updated_at = ?, platform = ? WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, body)
            if let resolvedAt { sqlite3_bind_double(stmt, 2, resolvedAt) } else { sqlite3_bind_null(stmt, 2) }
            sqlite3_bind_double(stmt, 3, remoteUpdatedAt)
            if let platform { bindText(stmt, 4, platform) } else { sqlite3_bind_null(stmt, 4) }
            sqlite3_bind_int64(stmt, 5, id)
            try step(stmt)
            return true
        }
        let stmt = try prepare("""
            INSERT INTO feedback
                (text, device_id, created_at, resolved_at, uid, updated_at, platform, seq)
            VALUES (?, ?, ?, ?, ?, ?, ?,
                    COALESCE(?, (SELECT COALESCE(MAX(seq), 0) + 1 FROM feedback)))
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, body)
        if let deviceID { bindText(stmt, 2, deviceID) } else { sqlite3_bind_null(stmt, 2) }
        sqlite3_bind_double(stmt, 3, createdAt)
        if let resolvedAt { sqlite3_bind_double(stmt, 4, resolvedAt) } else { sqlite3_bind_null(stmt, 4) }
        bindText(stmt, 5, uid)
        sqlite3_bind_double(stmt, 6, remoteUpdatedAt)
        if let platform { bindText(stmt, 7, platform) } else { sqlite3_bind_null(stmt, 7) }
        // A peer's number is adopted as-is. Only a note that arrives WITHOUT one — from a build
        // that predates this — gets a fresh number here.
        if let seq { sqlite3_bind_int64(stmt, 8, seq) } else { sqlite3_bind_null(stmt, 8) }
        try step(stmt)
        return true
    }

    /// Resolve two notes claiming the same number.
    ///
    /// Possible when two devices each create a note before hearing from the other: both pick
    /// `max + 1` and both are right locally. The older note (by creation instant, uid breaking a tie)
    /// keeps the number and the newer one moves to the end — a rule that reads the same data on every
    /// device and therefore reaches the same answer on every device, with no coordination.
    ///
    /// Returns how many notes were renumbered.
    @discardableResult
    public func normalizeFeedbackNumbers() throws -> Int {
        let stmt = try prepare("""
            SELECT id, uid, created_at, COALESCE(seq, id) FROM feedback
            WHERE uid IS NOT NULL ORDER BY COALESCE(seq, id), created_at, uid
            """)
        var rows: [(id: Int64, uid: String, createdAt: Double, seq: Int64)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append((sqlite3_column_int64(stmt, 0), text(stmt, 1),
                         sqlite3_column_double(stmt, 2), sqlite3_column_int64(stmt, 3)))
        }
        sqlite3_finalize(stmt)

        var claimed: [Int64: (createdAt: Double, uid: String)] = [:]
        var losers: [(id: Int64, createdAt: Double, uid: String)] = []
        for row in rows {
            if let held = claimed[row.seq] {
                // Whoever is older keeps it; the other is queued for a new number.
                if (row.createdAt, row.uid) < (held.createdAt, held.uid) {
                    claimed[row.seq] = (row.createdAt, row.uid)
                    if let displaced = rows.first(where: { $0.uid == held.uid }) {
                        losers.append((displaced.id, held.createdAt, held.uid))
                    }
                } else {
                    losers.append((row.id, row.createdAt, row.uid))
                }
            } else {
                claimed[row.seq] = (row.createdAt, row.uid)
            }
        }
        guard !losers.isEmpty else { return 0 }

        var next = (claimed.keys.max() ?? 0) + 1
        // Renumbered in creation order, so the tail reads chronologically like the rest of the list.
        for loser in losers.sorted(by: { ($0.createdAt, $0.uid) < ($1.createdAt, $1.uid) }) {
            let up = try prepare("UPDATE feedback SET seq = ?, updated_at = ? WHERE id = ?")
            sqlite3_bind_int64(up, 1, next)
            sqlite3_bind_double(up, 2, Date().timeIntervalSince1970)
            sqlite3_bind_int64(up, 3, loser.id)
            try step(up)
            sqlite3_finalize(up)
            next += 1
        }
        return losers.count
    }

    // MARK: - Reservations

    /// Non-negotiables, in name order so the list doesn't reshuffle as rows are edited.
    public func listReservations() throws -> [Reservation] {
        let stmt = try prepare("SELECT id, name, COALESCE(weekdays, 127), seconds_per_day "
                             + "FROM reservations ORDER BY name COLLATE NOCASE, id")
        defer { sqlite3_finalize(stmt) }
        var out: [Reservation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Reservation(id: sqlite3_column_int64(stmt, 0),
                                   name: text(stmt, 1),
                                   weekdays: Weekdays(rawValue: Int(sqlite3_column_int(stmt, 2))),
                                   secondsPerDay: sqlite3_column_double(stmt, 3)))
        }
        return out
    }

    @discardableResult
    public func addReservation(name: String, weekdays: Weekdays = .all,
                               secondsPerDay: TimeInterval) throws -> Int64? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, secondsPerDay > 0 else { return nil }
        let stmt = try prepare("INSERT INTO reservations (name, weekdays, seconds_per_day, uid, updated_at) "
                             + "VALUES (?, ?, ?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, trimmed)
        sqlite3_bind_int(stmt, 2, Int32(weekdays.rawValue))
        sqlite3_bind_double(stmt, 3, secondsPerDay)
        bindText(stmt, 4, UUID().uuidString)
        sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
        try step(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    public func updateReservation(id: Int64, name: String? = nil, weekdays: Weekdays? = nil,
                                 secondsPerDay: TimeInterval? = nil) throws {
        // COALESCE so a caller can change one field without restating the others — the trap that made
        // editing an allocation's hours wipe its weekday selection.
        let stmt = try prepare("""
            UPDATE reservations SET name = COALESCE(?, name), weekdays = COALESCE(?, weekdays),
                   seconds_per_day = COALESCE(?, seconds_per_day), updated_at = ?
            WHERE id = ?
            """)
        defer { sqlite3_finalize(stmt) }
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            bindText(stmt, 1, name.trimmingCharacters(in: .whitespacesAndNewlines))
        } else { sqlite3_bind_null(stmt, 1) }
        if let weekdays { sqlite3_bind_int(stmt, 2, Int32(weekdays.rawValue)) }
        else { sqlite3_bind_null(stmt, 2) }
        if let secondsPerDay, secondsPerDay > 0 { sqlite3_bind_double(stmt, 3, secondsPerDay) }
        else { sqlite3_bind_null(stmt, 3) }
        sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 5, id)
        try step(stmt)
    }

    public func deleteReservation(id: Int64) throws {
        try transaction {
            // Tombstoned, or a peer re-adds it on the next sync.
            try recordTombstoneLocked(uid: try uidLocked(table: "reservations", id: id),
                                      kind: "reservation")
            let stmt = try prepare("DELETE FROM reservations WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            try step(stmt)
        }
    }

    public func reservationsForExport() throws -> [(uid: String, name: String, weekdays: Int,
                                                    secondsPerDay: TimeInterval,
                                                    updatedAt: TimeInterval)] {
        let stmt = try prepare("SELECT uid, name, COALESCE(weekdays, 127), seconds_per_day, "
                             + "COALESCE(updated_at, 0) FROM reservations WHERE uid IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var out: [(String, String, Int, TimeInterval, TimeInterval)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((text(stmt, 0), text(stmt, 1), Int(sqlite3_column_int(stmt, 2)),
                        sqlite3_column_double(stmt, 3), sqlite3_column_double(stmt, 4)))
        }
        return out
    }

    /// Insert or update from a peer, keyed on uid, newest write winning.
    @discardableResult
    public func applyRemoteReservation(uid: String, name: String, weekdays: Int,
                                       secondsPerDay: TimeInterval,
                                       remoteUpdatedAt: TimeInterval) throws -> Bool {
        if let id = try localID(table: "reservations", uid: uid) {
            guard remoteUpdatedAt > (try updatedAt(table: "reservations", id: id) ?? 0) else {
                return false
            }
            let stmt = try prepare("UPDATE reservations SET name = ?, weekdays = ?, "
                                 + "seconds_per_day = ?, updated_at = ? WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, name)
            sqlite3_bind_int(stmt, 2, Int32(weekdays))
            sqlite3_bind_double(stmt, 3, secondsPerDay)
            sqlite3_bind_double(stmt, 4, remoteUpdatedAt)
            sqlite3_bind_int64(stmt, 5, id)
            try step(stmt)
            return true
        }
        let stmt = try prepare("INSERT INTO reservations (name, weekdays, seconds_per_day, uid, updated_at) "
                             + "VALUES (?, ?, ?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name)
        sqlite3_bind_int(stmt, 2, Int32(weekdays))
        sqlite3_bind_double(stmt, 3, secondsPerDay)
        bindText(stmt, 4, uid)
        sqlite3_bind_double(stmt, 5, remoteUpdatedAt)
        try step(stmt)
        return true
    }

    // MARK: - Shared settings

    /// Preferences that govern what gets RECORDED, so they can't be allowed to differ per device.
    ///
    /// The reported symptom: every over-30-minute session came from one Mac, because
    /// `autoPauseMinutes` lived in that machine's `UserDefaults` and nothing carried it. A threshold
    /// that decides where an interval ends is part of the data model, not a local taste like window
    /// size — so these travel, and cosmetic preferences deliberately don't.
    /// Everything that changes what gets recorded or what a number MEANS.
    ///
    /// Deliberately excluded, and why:
    ///  • `syncFolderPath` — a filesystem path on one machine. A phone has no such path, and sending
    ///    one Mac's path to another would point it at a folder that isn't there.
    ///  • `syncMode` — HOW this device reaches the shared data (Drive, a folder, or off). Syncing it
    ///    could switch sync off everywhere at once, using the very channel it just closed.
    ///  • `googleClientID` — per-platform by construction: an iOS OAuth client has no secret and a
    ///    reversed-client-id redirect, a Desktop one doesn't.
    ///  • `deviceLabel` — it names the device; being different is the entire point.
    public static let syncedSettingKeys = [
        "autoPauseMinutes", "idleNudgeMinutes", "promptsEnabled",
        // Changes what "focused" MEANS, so two devices with different values disagree about the same
        // recorded day — the metric stops being comparable across devices, which is worse than it
        // being set to a value you'd not have picked.
        "deepBlockMinutes",
        // Same argument, one level down: it decides which pauses count as breaking a block at all.
        "microPauseSeconds",
        // A rule about the day. Two devices nagging on different cycles each interrupt you at their
        // own rhythm, which is how you end up with twice as many prompts as you configured.
        "breakEveryMinutes", "breakRestMinutes",
        // The denominator of "Tracked": 4h of a 16h day and 4h of a 12h day are different claims.
        "wakingHours",
        // Cosmetic, and included anyway. It's a rendering preference rather than a fact about the
        // data, so this is the one that could reasonably have gone either way — but a highlight that
        // dims by 85% here and 40% there makes the same page read differently for no reason.
        "highlightDimPercent",
        // Published as synced since it was added, but missing from this list, so every peer rejected it
        // and the "quiet after" threshold never left the device it was set on.
        "dormantAfterDays",
    ]

    public func setSetting(_ key: String, value: String, at when: Date = Date()) throws {
        let stmt = try prepare("""
            INSERT INTO settings (key, value, updated_at) VALUES (?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        bindText(stmt, 2, value)
        sqlite3_bind_double(stmt, 3, when.timeIntervalSince1970)
        try step(stmt)
    }

    public func settingsForExport() throws -> [(key: String, value: String,
                                                updatedAt: TimeInterval)] {
        let stmt = try prepare("SELECT key, value, updated_at FROM settings")
        defer { sqlite3_finalize(stmt) }
        var out: [(String, String, TimeInterval)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((text(stmt, 0), text(stmt, 1), sqlite3_column_double(stmt, 2)))
        }
        return out
    }

    public func settingValue(_ key: String) throws -> (value: String, updatedAt: TimeInterval)? {
        let stmt = try prepare("SELECT value, updated_at FROM settings WHERE key = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (text(stmt, 0), sqlite3_column_double(stmt, 1))
    }

    /// Last write wins, per key. Returns true when the local value actually changed, so the caller
    /// knows whether to tell the app to adopt it.
    @discardableResult
    public func applyRemoteSetting(key: String, value: String,
                                   remoteUpdatedAt: TimeInterval) throws -> Bool {
        // Unknown keys are ignored rather than stored: a newer build syncing a setting this one has
        // never heard of would otherwise accumulate rows nothing reads.
        guard Self.syncedSettingKeys.contains(key) else { return false }
        if let existing = try settingValue(key) {
            guard remoteUpdatedAt > existing.updatedAt else { return false }
            if existing.value == value {
                // Same value, newer stamp: record the stamp so the clocks converge, but don't
                // report a change nobody has to act on.
                try setSetting(key, value: value,
                               at: Date(timeIntervalSince1970: remoteUpdatedAt))
                return false
            }
        }
        try setSetting(key, value: value, at: Date(timeIntervalSince1970: remoteUpdatedAt))
        return true
    }

    // MARK: - Feedback attachments

    /// A note's sync uid. Attachments hang off the uid, not the row id, so the UI needs to ask.
    public func feedbackUID(id: Int64) throws -> String? {
        try uidLocked(table: "feedback", id: id)
    }

    public func fileURL(forAttachment uid: String) -> URL {
        attachmentsDirectory.appendingPathComponent("\(uid).png")
    }

    /// Store `png` against a note and return the row. The caller has already converted whatever was
    /// on the clipboard to PNG bytes; Core doesn't touch image formats so it stays UI-free.
    @discardableResult
    public func addAttachment(toFeedback id: Int64, png: Data,
                              filename: String = "screenshot.png",
                              at when: Date = Date()) throws -> FeedbackAttachment? {
        guard let noteUID = try uidLocked(table: "feedback", id: id) else { return nil }
        let uid = UUID().uuidString
        // File first: a row pointing at bytes that were never written is a broken thumbnail, while
        // bytes with no row are invisible and get swept up later.
        try png.write(to: fileURL(forAttachment: uid), options: .atomic)
        let stmt = try prepare("""
            INSERT INTO feedback_attachments
                (feedback_uid, uid, filename, byte_size, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, noteUID)
        bindText(stmt, 2, uid)
        bindText(stmt, 3, filename)
        sqlite3_bind_int64(stmt, 4, Int64(png.count))
        sqlite3_bind_double(stmt, 5, when.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 6, Date().timeIntervalSince1970)
        try step(stmt)
        // Touch the note so peers re-read it and notice the new manifest entry.
        try touchFeedback(id: id)
        return FeedbackAttachment(id: sqlite3_last_insert_rowid(db), feedbackUID: noteUID, uid: uid,
                                  filename: filename, byteSize: png.count, createdAt: when,
                                  hasLocalFile: true)
    }

    /// Every attachment, grouped by the uid of the note it belongs to — one query for a whole list
    /// rather than one per row.
    public func attachmentsByFeedbackUID() throws -> [String: [FeedbackAttachment]] {
        let stmt = try prepare("""
            SELECT id, feedback_uid, uid, filename, byte_size, created_at
            FROM feedback_attachments WHERE uid IS NOT NULL ORDER BY created_at ASC
            """)
        defer { sqlite3_finalize(stmt) }
        var out: [String: [FeedbackAttachment]] = [:]
        let fm = FileManager.default
        while sqlite3_step(stmt) == SQLITE_ROW {
            let uid = text(stmt, 2)
            let noteUID = text(stmt, 1)
            out[noteUID, default: []].append(FeedbackAttachment(
                id: sqlite3_column_int64(stmt, 0),
                feedbackUID: noteUID,
                uid: uid,
                filename: text(stmt, 3),
                byteSize: Int(sqlite3_column_int64(stmt, 4)),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
                hasLocalFile: fm.fileExists(atPath: fileURL(forAttachment: uid).path)))
        }
        return out
    }

    public func deleteAttachment(id: Int64) throws {
        let uid = try uidLocked(table: "feedback_attachments", id: id)
        try transaction {
            if let uid {
                try recordTombstoneLocked(uid: uid, kind: "feedback_attachment")
            }
            let stmt = try prepare("DELETE FROM feedback_attachments WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            try step(stmt)
        }
        if let uid { try? FileManager.default.removeItem(at: fileURL(forAttachment: uid)) }
    }

    /// Bump a note's `updated_at` without changing it — used when something attached to it changed.
    private func touchFeedback(id: Int64) throws {
        let stmt = try prepare("UPDATE feedback SET updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 2, id)
        try step(stmt)
    }

    /// Attachments whose bytes this device hasn't got yet — what the transport should go and fetch.
    public func attachmentsMissingBytes() throws -> [FeedbackAttachment] {
        try attachmentsByFeedbackUID().values.flatMap { $0 }.filter { !$0.hasLocalFile }
    }

    /// Attachments whose bytes haven't been handed to the transport yet.
    public func attachmentsNeedingUpload() throws -> [FeedbackAttachment] {
        let stmt = try prepare("""
            SELECT id, feedback_uid, uid, filename, byte_size, created_at
            FROM feedback_attachments WHERE uid IS NOT NULL AND uploaded_at IS NULL
            """)
        defer { sqlite3_finalize(stmt) }
        var out: [FeedbackAttachment] = []
        let fm = FileManager.default
        while sqlite3_step(stmt) == SQLITE_ROW {
            let uid = text(stmt, 2)
            // Only what this device actually holds: a row that arrived from a peer has nothing to
            // upload, and marking it done would strand the image if that peer disappeared.
            guard fm.fileExists(atPath: fileURL(forAttachment: uid).path) else { continue }
            out.append(FeedbackAttachment(
                id: sqlite3_column_int64(stmt, 0), feedbackUID: text(stmt, 1), uid: uid,
                filename: text(stmt, 3), byteSize: Int(sqlite3_column_int64(stmt, 4)),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
                hasLocalFile: true))
        }
        return out
    }

    public func markAttachmentUploaded(uid: String, at when: Date = Date()) throws {
        let stmt = try prepare("UPDATE feedback_attachments SET uploaded_at = ? WHERE uid = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, when.timeIntervalSince1970)
        bindText(stmt, 2, uid)
        try step(stmt)
    }

    /// Write bytes that arrived from a peer.
    public func storeAttachmentBytes(uid: String, png: Data) throws {
        try png.write(to: fileURL(forAttachment: uid), options: .atomic)
    }

    public func attachmentsForExport() throws -> [(uid: String, feedbackUID: String,
                                                   filename: String, byteSize: Int,
                                                   createdAt: TimeInterval,
                                                   updatedAt: TimeInterval)] {
        let stmt = try prepare("""
            SELECT uid, feedback_uid, filename, byte_size, created_at, COALESCE(updated_at, 0)
            FROM feedback_attachments WHERE uid IS NOT NULL
            """)
        defer { sqlite3_finalize(stmt) }
        var out: [(String, String, String, Int, TimeInterval, TimeInterval)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((text(stmt, 0), text(stmt, 1), text(stmt, 2),
                        Int(sqlite3_column_int64(stmt, 3)),
                        sqlite3_column_double(stmt, 4), sqlite3_column_double(stmt, 5)))
        }
        return out
    }

    /// An attachment is immutable once written, so a peer's copy is either new or already known —
    /// there's no field to overwrite and no LWW to run.
    @discardableResult
    public func applyRemoteAttachment(uid: String, feedbackUID: String, filename: String,
                                      byteSize: Int, createdAt: TimeInterval,
                                      remoteUpdatedAt: TimeInterval) throws -> Bool {
        if try localID(table: "feedback_attachments", uid: uid) != nil { return false }
        let stmt = try prepare("""
            INSERT INTO feedback_attachments
                (feedback_uid, uid, filename, byte_size, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, feedbackUID)
        bindText(stmt, 2, uid)
        bindText(stmt, 3, filename)
        sqlite3_bind_int64(stmt, 4, Int64(byteSize))
        sqlite3_bind_double(stmt, 5, createdAt)
        sqlite3_bind_double(stmt, 6, remoteUpdatedAt)
        try step(stmt)
        return true
    }

    // MARK: - Transactions

    private func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    // MARK: - sqlite helpers (mirrors muesli's DictationStore)

    private func exec(_ sql: String) throws {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            throw lastError()
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastError()
        }
        return stmt
    }

    private func step(_ stmt: OpaquePointer?) throws {
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastError()
        }
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
    }

    private func text(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let pointer = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: pointer)
    }

    private func lastError() -> TimesliceError {
        TimesliceError.database(
            code: sqlite3_errcode(db),
            message: String(cString: sqlite3_errmsg(db))
        )
    }
}

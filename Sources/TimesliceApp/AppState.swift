import Foundation
import Combine
import TimesliceCore

/// Displayable state derived from the store. Re-runs queries on `dataDidChange`.
@MainActor
final class AppState: ObservableObject {
    private let store: IntervalStore
    let engine: TimerEngine

    /// The selection the Planner and Metrics SHARE: which allocation you're looking at, and which day.
    ///
    /// Two pages asking about the same thing should not each keep their own answer. Picking `office` in the
    /// Planner and switching to Metrics used to land on an unfiltered page, and stepping back a week in one
    /// left the other where it was — so comparing "what did I plan" with "what happened" meant setting the
    /// same filter twice.
    ///
    /// Deliberately just these two fields. Metrics' multi-select stays local to Metrics, because "these two
    /// allocations combined" is a question the Planner can't ask and shouldn't inherit.
    struct SharedFilter: Equatable {
        var subject: TargetSubject?
        /// Any day inside the period being looked at.
        var day: Date?
        /// The granularity being looked at, so the two pages agree on the PERIOD and not just the date.
        ///
        /// Without it, leaving the Planner on a week landed Metrics on the first DAY of that week — which
        /// is technically the same anchor and the wrong question. Metrics' finer and coarser units have no
        /// Planner equivalent, so the Planner maps them: anything up to a week reads as a week, anything
        /// longer as a month.
        var unit: RangeUnit?
    }
    @Published var sharedFilter = SharedFilter()

    /// A one-shot request to switch to Metrics and show a specific day.
    ///
    /// Separate from `sharedFilter` because it carries an INTENT to navigate, not just state: the tab only
    /// changes when this is set, so adopting a shared selection can't yank you off the page you're on.
    ///
    /// Lives here because it crosses two tabs that don't know about each other: the Planner sets it,
    /// `MainWindowView` switches tab when it appears, and `MetricsView` consumes and clears it. The
    /// question it answers is the one a blob provokes — "what WAS that unallocated 2.4h?" — which the
    /// Metrics page already answers properly for a given day.
    struct MetricsHandoff: Equatable {
        let day: Date
        /// What to pin. A LIST, because "unallocated" is not one subject — it's every task no allocation
        /// covers, and Metrics can express that only as a multi-selection of those tasks. Empty asks for
        /// the day alone.
        let subjects: [TargetSubject]
    }
    @Published var metricsHandoff: MetricsHandoff?

    /// Exposed for views that perform task CRUD, then call `reload()`.
    var storeForEditing: IntervalStore { store }

    /// Active (non-archived) tasks only — used for selection/navigation.
    @Published var projects: [Project] = []
    /// Groups above tasks (Inbox is implicit — a task with `taskProjectID == nil`).
    @Published var taskProjects: [TaskProject] = []
    /// Active-task totals for the Today and All-Time scopes.
    @Published var todayTotals: [ProjectTotal] = []
    @Published var allTimeTotals: [ProjectTotal] = []
    /// Archived (finished) tasks with their all-time totals.
    @Published var archivedTotals: [ProjectTotal] = []
    @Published var scope: TimeScope = .today

    /// Another device's timer, running now and not yet in its synced rows. Set by `SyncController` on
    /// every poll; see `LiveElsewhere`. Without it a phone timing for an hour was invisible here — no
    /// row lit, no time — so there was nothing to see, or switch away from.
    @Published var liveElsewhere: LiveElsewhere?
    /// That device's own name, for "on iPhone".
    @Published var liveElsewhereDevice: String?
    /// Only while this Mac isn't timing. Starting here is a takeover, and the other device yields on its
    /// next sync — showing both as live in the meantime would count the same minutes twice.
    var activeElsewhere: LiveElsewhere? { engine.runningSince == nil ? liveElsewhere : nil }
    /// Today's share of the other device's unpublished time for `projectID`, 0 for any other task.
    func elsewhereSeconds(projectID: Int64, now: Date = Date()) -> TimeInterval {
        guard let live = activeElsewhere, live.projectID == projectID else { return 0 }
        return live.seconds(now: now, notBefore: Calendar.current.startOfDay(for: now))
    }

    /// How the task list is arranged: grouped under projects, or one flat list most-recently-worked first.
    ///
    /// Recent is the switcher's own order, so the window and the revolver agree about what "the task I was
    /// just on" means. Persisted, and local to this Mac — it's how you like to look at the list, not a fact
    /// about your data.
    enum ListOrder: String, CaseIterable, Identifiable {
        case projects = "Projects"
        case recent = "Recent"
        var id: String { rawValue }
    }
    @Published var listOrder: ListOrder =
        // `ORDER=recent scripts/shot.sh projects` renders either arrangement without touching the setting.
        ListOrder(rawValue: ProcessInfo.processInfo.environment["TIMESLICE_LIST_ORDER"] ?? "")
        ?? ListOrder(rawValue: UserDefaults.standard.string(forKey: "taskListOrder") ?? "") ?? .projects {
        didSet { UserDefaults.standard.set(listOrder.rawValue, forKey: "taskListOrder") }
    }

    /// Last time each task was tracked. Cached on reload so the recent list can sort without querying the
    /// store on every render.
    @Published private(set) var lastActivityByTask: [Int64: Date] = [:]

    /// `visibleTotals`, most recently worked first: the running task, then by last activity, then tasks
    /// never tracked, newest first. Finished tasks sink to the bottom, as in the popover.
    var recentVisibleTotals: [ProjectTotal] {
        // A task timing on another device is the one you're on, wherever it's running.
        let running = engine.runningProjectID ?? activeElsewhere?.projectID
        return visibleTotals.sorted { a, b in
            if a.project.finished != b.project.finished { return !a.project.finished }
            if (a.project.id == running) != (b.project.id == running) { return a.project.id == running }
            let la = lastActivityByTask[a.project.id], lb = lastActivityByTask[b.project.id]
            switch (la, lb) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.project.id > b.project.id
            }
        }
    }
    @Published var selectedProjectID: Int64?

    /// Whether the global hotkeys are actually live.
    ///
    /// Published here, rather than read off `GlobalHotkeyManager`, because the manager is owned by the
    /// AppDelegate while `AppState` is the thing every view already sees. It needs to be visible at all:
    /// the event tap failing left the switcher dead with nothing on screen saying so, and the way that
    /// happens is mundane — macOS ties the Accessibility grant to the code signature, an ad-hoc signature
    /// changes on every build, and a grant re-enabled AFTER launch is not picked up by a process macOS
    /// has already answered "not trusted".
    @Published var hotkeysActive = false

    /// True when macOS Secure Input is on. It stops EVERY event tap from receiving keys, so the hotkeys
    /// are dead while it is set even though permission, tap creation and the tap list all look perfect.
    /// Seen stuck on for hours, attributed to `loginwindow`, with nothing anywhere saying so.
    @Published var secureInputBlocking = false

    private var cancellables: Set<AnyCancellable> = []

    init(store: IntervalStore, engine: TimerEngine) {
        self.store = store
        self.engine = engine

        // Reload synchronously — the notification is posted on the main thread (engine is
        // @MainActor), and an async hop here leaves a stale window where totals lag the timer
        // (e.g. pausing briefly shows the pre-session total).
        NotificationCenter.default.publisher(for: TimesliceNotifications.dataDidChange)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)
        // Today has to turn over AT midnight. It was only ever rebuilt on a reload, so the rows sat on
        // yesterday's numbers until something unrelated happened — the next 20-minute roll, say —
        // and then all reset at once, minutes later.
        NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)
    }

    /// The active-task totals to display for the current scope.
    var visibleTotals: [ProjectTotal] {
        // Quiet tasks leave Today — the point of marking them at all. A task untouched for weeks isn't
        // what today is about; it keeps its moon in All Time, and returns to Today the moment you track
        // it, because dormancy is derived rather than stored.
        //
        // Filtered HERE and not in `todayTotals`, because the menu-bar popover and the global switcher
        // read that list too, and starting a quiet task is precisely how it stops being quiet. Hiding it
        // there would leave it unreachable from the surface you'd use to revive it.
        scope == .today
            ? todayTotals.filter { !dormantTaskIDs.contains($0.project.id) }
            : allTimeTotals
    }

    /// Ids of the rows ↑/↓ can land on in the window, matching what the list actually shows.
    private var arrowableIDs: [Int64] {
        if listOrder == .recent { return recentVisibleTotals.map(\.project.id) }
        return scope == .today
            ? selectableProjects.filter { !dormantTaskIDs.contains($0.id) }.map(\.id)
            : selectableProjects.map(\.id)
    }

    func reload() {
        projects = (try? store.listProjects(includeArchived: false)) ?? []
        allProjectsCache = (try? store.listProjects(includeArchived: true)) ?? []
        taskProjects = (try? store.listTaskProjects()) ?? []
        // Shades are derived from both lists above — a task moved between projects, or a sibling
        // archived, changes them — so the memo dies with the data it was derived from.
        displayColorCache.removeAll(keepingCapacity: true)
        reloadTags()
        recomputeDormancy()
        recomputeTotals()
        // Keep selection on an existing active task.
        if selectedProjectID == nil || !projects.contains(where: { $0.id == selectedProjectID }) {
            selectedProjectID = projects.first?.id
        }
    }

    /// Re-mark quiet tasks the moment the threshold changes, rather than at the next reload.
    ///
    /// Reading the threshold at reload time (below) is enough for correctness but wrong to use: turning
    /// "Quiet after" from 30d down to 10d left the list unchanged until something else happened to
    /// trigger a reload, which reads as the setting doing nothing. Only this one key needs watching —
    /// everything else the settings own is read at render time by whoever draws it.
    func observeQuietThreshold(_ settings: AppSettings) {
        settings.$dormantAfterDays
            .dropFirst()
            .removeDuplicates()
            // The NEW value, threaded through: `@Published` fires in willSet, so `AppSettings` hasn't
            // written it to UserDefaults yet and re-reading the store here would recompute with the old
            // threshold — the setting would appear to lag one change behind.
            .sink { [weak self] days in
                guard let self else { return }
                self.recomputeDormancy(days: days)
                // Today's contents depend on the quiet set now, so the lists have to be rebuilt too.
                self.recomputeTotals()
            }
            .store(in: &cancellables)
    }

    /// Which tasks have gone quiet, and for how long.
    ///
    /// The threshold is read from `AppSettings` at the point of use rather than injected, so a reload and
    /// a settings change both land on the same code.
    private func recomputeDormancy(days override: Int? = nil) {
        // A capture run can force a threshold, so the quiet state is reviewable on a database where
        // everything has been touched this month.
        let days = ProcessInfo.processInfo.environment["TIMESLICE_DORMANT_DAYS"].flatMap { Int($0) }
            ?? override
            ?? UserDefaults.standard.object(forKey: "dormantAfterDays") as? Int ?? 30
        let activity = (try? store.lastActivityByProject()) ?? [:]
        lastActivityByTask = activity
        dormantTaskIDs = Dormancy.dormantTaskIDs(lastActivity: activity,
                                                 created: (try? store.projectCreationDates()) ?? [:],
                                                 tasks: projects, afterDays: days)
        var quiet: [Int64: Int] = [:]
        for task in projects {
            quiet[task.id] = Dormancy.daysSince(activity[task.id]) ?? -1
        }
        quietDaysByTask = quiet
    }

    /// Tags a project carries, for display on its header row.
    ///
    /// Cached here rather than queried from the view: a row-level lookup would issue a DB query per
    /// project per render, which is the same trap the metrics legend already documents.
    @Published private(set) var tagsByProject: [Int64: [Tag]] = [:]
    @Published private(set) var allTags: [Tag] = []

    /// A task's OWN tags — not the ones it inherits from its project.
    ///
    /// Only the direct ones, because the inherited ones are already on the section header the task
    /// sits under: repeating "office" on all nine of that project's tasks would be nine copies of one
    /// fact. What a task row can't otherwise tell you is the tag it carries on top of that.
    @Published private(set) var ownTagsByTask: [Int64: [Tag]] = [:]
    /// Tasks nothing has been tracked against for `AppSettings.dormantAfterDays`.
    ///
    /// Derived on every reload rather than stored — see `Dormancy`. Held here so the list doesn't run the
    /// query per row.
    @Published private(set) var dormantTaskIDs: Set<Int64> = []
    /// Task id → days since it was last tracked, for the row's tooltip.
    @Published private(set) var quietDaysByTask: [Int64: Int] = [:]

    private func reloadTags() {
        allTags = (try? store.listTags()) ?? []
        let byID = Dictionary(uniqueKeysWithValues: allTags.map { ($0.id, $0) })
        var map: [Int64: [Tag]] = [:]
        for group in taskProjects {
            let ids = (try? store.tagIDs(for: .project(group.id))) ?? []
            let tags = ids.compactMap { byID[$0] }
            if !tags.isEmpty { map[group.id] = tags.sorted { $0.sortOrder < $1.sortOrder } }
        }
        tagsByProject = map

        // ONE query for every task, not one per row: a per-row lookup is the trap the comment above
        // warns about, and there are two orders of magnitude more tasks than projects.
        var byTask: [Int64: [Tag]] = [:]
        for (taskID, ids) in (try? store.directTagIDsByTask()) ?? [:] {
            let tags = ids.compactMap { byID[$0] }
            if !tags.isEmpty { byTask[taskID] = tags.sorted { $0.sortOrder < $1.sortOrder } }
        }
        ownTagsByTask = byTask
    }

    private func recomputeTotals() {
        let now = Date()
        // Totals are computed over CLOSED intervals only. The currently-running task's live
        // time is added on top via `liveSeconds(base:projectID:)` in the view, so the running
        // row can tick at display framerate without re-querying the DB every frame.
        let closed = ((try? store.intervals()) ?? []).filter { !$0.isRunning }
        let active = projects
        let archived = (try? store.listProjects(includeArchived: true))?.filter { $0.archived } ?? []
        // Unfinished tasks first (in sort order); finished tasks sink to the end of the list.
        let byFinished: (ProjectTotal, ProjectTotal) -> Bool = { a, b in
            if a.project.finished != b.project.finished { return !a.project.finished }
            return a.project.sortOrder < b.project.sortOrder
        }
        allTimeTotals = Aggregations.allTimeTotals(projects: active, intervals: closed, now: now).sorted(by: byFinished)
        // Today shows unfinished tasks plus anything finished *today* (struck through) — so a task
        // you completed yesterday clears out of Today but stays in All Time.
        let todayVisible = active.filter { $0.showsInToday(now: now) }
        todayTotals = Aggregations.todayTotals(projects: todayVisible, intervals: closed, now: now).sorted(by: byFinished)
        archivedTotals = Aggregations.allTimeTotals(projects: archived, intervals: closed, now: now)
        // A project is retired when it has tasks and every one of them is archived. "Has tasks"
        // matters: a project created a moment ago is empty too, and it must stay in the active list
        // or its first task has nowhere to go.
        let activeGroups = Set(active.compactMap(\.taskProjectID))
        retiredGroupIDs = Set(archived.compactMap(\.taskProjectID)).subtracting(activeGroups)
    }

    /// Projects whose tasks are all archived — shown under Archived, not in the active list.
    @Published private(set) var retiredGroupIDs: Set<Int64> = []

    /// `todayTotals` in recency order — most recently worked first, finished tasks last.
    ///
    /// Reads the FROZEN switcher order rather than recomputing recency, so this stays a cheap
    /// re-render: `recencyOrderedProjects` queries the DB, and a computed property feeding a list
    /// would do that on every frame. The popover opens a session, so the order is stable while it's
    /// on screen and only re-ranks the next time you open it.
    var recencyOrderedTodayTotals: [ProjectTotal] {
        let rank = Dictionary(uniqueKeysWithValues:
            switcherProjects.enumerated().map { ($1.id, $0) })
        return todayTotals.sorted { a, b in
            if a.project.finished != b.project.finished { return !a.project.finished }
            let ra = rank[a.project.id] ?? Int.max, rb = rank[b.project.id] ?? Int.max
            if ra != rb { return ra < rb }
            return a.project.id < b.project.id
        }
    }

    /// Live displayed seconds for a total row: the committed (closed) base plus the running
    /// task's elapsed if this row is the one currently timing.
    func liveSeconds(base: TimeInterval, projectID: Int64) -> TimeInterval {
        guard engine.runningProjectID == projectID else { return base + elsewhereSeconds(projectID: projectID) }
        return base + engine.unrecordedToday
    }

    // MARK: - Task lifecycle
    //
    // Three independent states:
    //  • finished — done, but STILL counts in Today/All-Time; renders struck-through at the end
    //    of the active list (like Apple's completed reminders). Toggle back with `unfinish`.
    //  • archived — removed from Today/All-Time entirely; lives in the Archived section.
    //  • running — the live timer (handled by TimerEngine).

    /// Mark a task finished: stop its timer and clear it as current. Stays visible + counted, struck.
    func finish(projectID: Int64) {
        engine.clearIfCurrent(projectID: projectID)
        try? store.setProjectFinished(id: projectID, finished: true)
        reload()
    }

    /// Un-finish (resume) a task back to an active, un-struck state.
    func unfinish(projectID: Int64) {
        try? store.setProjectFinished(id: projectID, finished: false)
        reload()
    }

    /// Archive: remove from Today/All-Time into the Archived section. Stops its timer if running.
    func archive(projectID: Int64) {
        engine.clearIfCurrent(projectID: projectID)
        try? store.setProjectArchived(id: projectID, archived: true)
        reload()
    }

    /// Unarchive: bring an archived task back to the active list.
    func unarchive(projectID: Int64) {
        try? store.setProjectArchived(id: projectID, archived: false)
        reload()
    }

    /// Palette rows for `query` — active and finished tasks ranked for resuming. Archived ones
    /// are excluded: archiving is how you get a task *out* of the way, so resurfacing it in the
    /// quick-switch palette defeats the point.
    /// The palette's list scrolls, so the cap only exists to keep ranking cheap — 8 was tight
    /// enough that finished tasks fell off the end for anyone with a handful of active ones.
    func searchTasks(_ query: String, limit: Int = 40) -> [TaskMatch] {
        // Archived tasks are searchable once something is typed. Hiding them meant typing an archived
        // task's name offered only "Create", which made a second task of the same name and split its
        // history in two. The empty palette stays a list of live work — `TaskSearch.rank` tiers
        // archived last, and a recents list has no reason to show them at all.
        let typed = !TaskSearch.parse(query).name.isEmpty
        let all = (try? store.listProjects(includeArchived: typed)) ?? []
        let activity = (try? store.lastActivityByProject()) ?? [:]
        // Also match a task by its PROJECT's name — typing "inference" should surface the tasks
        // in that project, not just tasks literally called that. Built in Core so the phone's
        // search field uses the identical mapping.
        let groupNames = TaskSearch.groupNames(tasks: all, groups: taskProjects)
        return TaskSearch.rank(query: query, projects: all, lastActivity: activity,
                               groupNames: groupNames, limit: limit)
    }

    /// Time shown on a palette row: today's tracked seconds (live for the running task), falling
    /// back to the all-time total so tasks you last touched on an earlier day still show a number
    /// instead of a bare 0:00.
    func todaySeconds(for projectID: Int64) -> TimeInterval {
        let today = liveSeconds(
            base: todayTotals.first { $0.project.id == projectID }?.seconds ?? 0,
            projectID: projectID
        )
        if today > 0 { return today }
        // Fall back to the all-time total from the store — allTimeTotals only covers active
        // tasks, and the palette also lists finished/archived ones.
        let intervals = (try? store.intervals())?.filter { $0.projectID == projectID } ?? []
        return intervals.reduce(0) { $0 + $1.seconds() }
    }

    /// Resume an existing task from the palette: clear finished/archived as needed, then start it.
    /// This is what makes "mark done now, pick it back up later" frictionless — no duplicates.
    func resumeAndStart(projectID: Int64) {
        if let p = (try? store.listProjects(includeArchived: true))?.first(where: { $0.id == projectID }) {
            if p.archived { try? store.setProjectArchived(id: projectID, archived: false) }
            if p.finished { try? store.setProjectFinished(id: projectID, finished: false) }
        }
        reload()
        selectedProjectID = projectID
        engine.switchTo(projectID: projectID)
    }

    /// Create a new task and immediately start timing it. Returns the new task id.
    ///
    /// `groupName` comes from a `/project` token in the palette; the group is created if it
    /// doesn't exist yet, so "assign" and "create" are the same action.
    /// Create a task, filing it into `groupName` (created if needed). Returns the new/reused id.
    ///
    /// Shared with `addAndStart` so the in-window add field and the palette behave identically —
    /// they used to diverge, and the field silently ignored a `/project` token.
    @discardableResult
    func addTask(name: String, groupName: String? = nil) -> Int64? {
        // Resolve the group FIRST: reuse-by-name is scoped to a group, so creating the task before
        // knowing its group would match it against Inbox and could reuse the wrong task.
        var groupID: Int64?
        if let groupName, !groupName.isEmpty {
            groupID = try? store.upsertTaskProject(
                name: groupName, colorHex: Palette.color(forIndex: taskProjects.count))
        }
        // createProject(inGroup:) files it as well as scoping the duplicate check, so no follow-up.
        guard let id = try? store.createProject(name: name,
                                                colorHex: Palette.color(forIndex: projects.count),
                                                inGroup: groupID) else { return nil }
        // No follow-up `setTaskProject` needed: `createProject(inGroup:)` now actually files the
        // task. The old call was compensating for the parameter being ignored.
        reload()
        return id
    }

    @discardableResult
    func addAndStart(name: String, groupName: String? = nil) -> Int64? {
        guard let id = addTask(name: name, groupName: groupName) else { return nil }
        selectedProjectID = id
        engine.switchTo(projectID: id)
        return id
    }

    // MARK: - Grouping

    /// Colour a task should render in: its group's, or its own when in Inbox.
    ///
    /// This is the whole point of the feature — with 35 tasks the timeline was painting 35
    /// generated hues that started to look alike. Inheriting the group's colour collapses that
    /// to a handful without losing per-task detail (hover still names the task).
    /// The derivation itself lives in `Palette` (Core) so the iOS app and the Live Activity render
    /// the identical colour; this is just the binding to the state it needs. A SHADE of the project
    /// colour, not the flat colour: same hue so the group reads as one family, but distinct enough
    /// that adjacent blocks from two tasks in the same project don't merge into an indistinguishable
    /// band on the timeline.
    func displayColorHex(for task: Project) -> String {
        // Memoised, because this is called once PER ROW PER RENDER and the derivation is not cheap:
        // `Palette.shadeIndex` filters all ~208 tasks, sorts the survivors and linear-searches them,
        // then the shade goes hex -> HSV -> hex. In All Time that ran ~78 times per frame — the work
        // SwiftUI does while a scroll is in flight, which is what made it jagged. The inputs only
        // change on `reload()`, so computing it per frame bought nothing.
        if let cached = displayColorCache[task.id] { return cached }
        let hex = Palette.displayColorHex(for: task, groups: taskProjects, allTasks: allProjectsCache)
        displayColorCache[task.id] = hex
        return hex
    }

    /// Task id → display colour, rebuilt on `reload()`.
    ///
    /// Not `@Published`: it is derived from `allProjectsCache` and `taskProjects`, both of which are,
    /// so the views that read it are already invalidated when it changes. Publishing it too would
    /// emit a second change for the same reload.
    private var displayColorCache: [Int64: String] = [:]

    /// All tasks incl. archived — shades must stay stable even when a sibling is archived, so this
    /// can't just use the visible list. Refreshed in `reload()`.
    ///
    /// Must be @Published: `displayColorHex` reads it, so as a plain `var` a re-assignment
    /// changed colours in the store but never told SwiftUI to redraw.
    @Published private var allProjectsCache: [Project] = []

    func displayColorHex(forTaskID id: Int64) -> String {
        guard let task = projects.first(where: { $0.id == id })
            ?? (try? store.listProjects(includeArchived: true))?.first(where: { $0.id == id })
        else { return "#8E8E93" }
        return displayColorHex(for: task)
    }

    /// Move tasks into a group (creating it by name if needed), or to Inbox with `nil`.
    func assign(taskIDs: [Int64], toGroupNamed name: String?) {
        var groupID: Int64?
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            groupID = try? store.upsertTaskProject(
                name: name, colorHex: Palette.color(forIndex: taskProjects.count))
        }
        for id in taskIDs {
            try? store.setTaskProject(taskID: id, taskProjectID: groupID)
        }
        reload()
        NotificationCenter.default.post(name: TimesliceNotifications.dataDidChange, object: nil)
    }

    /// Move a project up or down in the display order. Also reorders the task list, the
    /// switcher and the palette, since all three read `orderedProjects`.
    func moveTaskProject(id: Int64, by delta: Int) {
        var ids = taskProjects.map(\.id)
        guard let from = ids.firstIndex(of: id) else { return }
        let to = from + delta
        guard to >= 0, to < ids.count else { return }
        ids.swapAt(from, to)
        try? store.setTaskProjectOrder(ids)
        reload()
        NotificationCenter.default.post(name: TimesliceNotifications.dataDidChange, object: nil)
    }

    /// Move `movedID` to where `targetID` currently sits, shifting the rest — the drag-and-drop
    /// equivalent of the old up/down buttons.
    func reorderTaskProject(_ movedID: Int64, toPositionOf targetID: Int64) {
        var ids = taskProjects.map(\.id)
        guard let from = ids.firstIndex(of: movedID),
              let to = ids.firstIndex(of: targetID), from != to else { return }
        ids.remove(at: from)
        ids.insert(movedID, at: to)
        try? store.setTaskProjectOrder(ids)
        reload()
        NotificationCenter.default.post(name: TimesliceNotifications.dataDidChange, object: nil)
    }

    /// Bulk lifecycle actions for every task in a group — the group-level equivalents of the
    /// per-row finish/archive buttons.
    func finishAll(taskIDs: [Int64]) {
        for id in taskIDs {
            engine.clearIfCurrent(projectID: id)
            try? store.setProjectFinished(id: id, finished: true)
        }
        reload()
        NotificationCenter.default.post(name: TimesliceNotifications.dataDidChange, object: nil)
    }

    func archiveAll(taskIDs: [Int64]) {
        for id in taskIDs {
            engine.clearIfCurrent(projectID: id)
            try? store.setProjectArchived(id: id, archived: true)
        }
        reload()
        NotificationCenter.default.post(name: TimesliceNotifications.dataDidChange, object: nil)
    }

    func unfinishAll(taskIDs: [Int64]) {
        for id in taskIDs { try? store.setProjectFinished(id: id, finished: false) }
        reload()
        NotificationCenter.default.post(name: TimesliceNotifications.dataDidChange, object: nil)
    }

    /// Short project label for compact rows (palette, switcher HUD) — nil for Inbox, so
    /// uncategorised tasks add no visual noise. Truncated to keep rows from growing.
    func shortGroupName(forTaskID id: Int64, max: Int = 12) -> String? {
        guard let task = allProjectsCache.first(where: { $0.id == id }),
              let groupID = task.taskProjectID,
              let group = taskProjects.first(where: { $0.id == groupID }) else { return nil }
        let name = group.name
        guard name.count > max else { return name }
        return String(name.prefix(max - 1)) + "…"
    }

    /// Per-group totals for the current scope, Inbox included.
    var visibleGroupTotals: [TaskProjectTotal] {
        Aggregations.rollUp(totals: visibleTotals, taskProjects: taskProjects)
    }

    /// Reset a task's tracked time to zero (keeps the task). Stops its timer if running.
    func reset(projectID: Int64) {
        engine.clearIfCurrent(projectID: projectID)
        try? store.resetProjectIntervals(id: projectID)
        reload()
    }

    /// Permanently delete a task and all its time.
    func delete(projectID: Int64) {
        engine.clearIfCurrent(projectID: projectID)
        try? store.deleteProject(id: projectID)
        reload()
    }

    // MARK: - Selection movement (for ↑/↓ and the global switcher)

    /// Active, not-yet-finished tasks — the ones you can cycle to and start timing.
    var selectableProjects: [Project] {
        orderedProjects.filter { !$0.finished }
    }

    /// Tasks in the order they're DISPLAYED: grouped by project (in project sort order), Inbox
    /// last, and within each group unfinished before finished.
    ///
    /// Arrow keys, the switcher and the palette all read this. They used to walk raw `projects`
    /// order, so once the list rendered grouped, ↑/↓ jumped around instead of moving to the
    /// visually adjacent row.
    var orderedProjects: [Project] {
        let groupRank: (Int64?) -> Int = { [taskProjects] gid in
            guard let gid else { return Int.max }        // Inbox always last
            return taskProjects.firstIndex { $0.id == gid } ?? Int.max - 1
        }
        return projects.sorted { a, b in
            let ra = groupRank(a.taskProjectID), rb = groupRank(b.taskProjectID)
            if ra != rb { return ra < rb }
            // Finished tasks sink within their group, mirroring the list.
            if a.finished != b.finished { return !a.finished }
            if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
            return a.id < b.id
        }
    }

    /// Today's tracked seconds per task id (live for the running task), for the switcher HUD.
    var todaySecondsByID: [Int64: TimeInterval] {
        var map: [Int64: TimeInterval] = [:]
        for total in todayTotals {
            map[total.project.id] = liveSeconds(base: total.seconds, projectID: total.project.id)
        }
        return map
    }

    // MARK: - Switcher session (recency order)

    /// Task order frozen for the duration of one switcher hold, nil when the switcher is closed.
    ///
    /// Frozen deliberately: recency is recomputed per session, so the row under the cursor can't
    /// shift while you're still cycling. And it's a *session* override rather than a change to
    /// `moveSelection` in general, because ↑/↓ inside the window must keep following the DISPLAYED
    /// (grouped) order — walking a different order there is what made the arrows jump around.
    private var switcherOrder: [Int64]?

    /// Tasks most-recently-worked first — the switcher's order.
    ///
    /// The rules live in `TaskOrdering.recencyOrdered` (Core) because the phone's task list and
    /// Action Button wheel need the identical ordering; see that function for why the current task
    /// is pinned and why untracked tasks form a stable tail.
    var recencyOrderedProjects: [Project] {
        TaskOrdering.recencyOrdered(
            display: selectableProjects,
            lastActivity: (try? store.lastActivityByProject()) ?? [:],
            // Pinned first even when it's the PHONE that's timing it, so the first tap of the
            // switcher moves off what's actually running rather than off what this Mac last paused.
            current: engine.runningProjectID ?? activeElsewhere?.projectID ?? engine.currentProjectID)
    }

    /// Freeze the switcher's order and return it, so the HUD and the cycling agree.
    func beginSwitcherSession() -> [Project] {
        let ordered = recencyOrderedProjects
        switcherOrder = ordered.map(\.id)
        return ordered
    }

    /// The frozen order (for redrawing the HUD mid-cycle), or plain recency if no session is open.
    var switcherProjects: [Project] {
        guard let ids = switcherOrder else { return recencyOrderedProjects }
        let byID = Dictionary(uniqueKeysWithValues: selectableProjects.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }

    func endSwitcherSession() { switcherOrder = nil }

    func moveSelection(by delta: Int) {
        // A switcher hold cycles the frozen recency order; everything else (↑/↓ in the list)
        // walks the displayed order.
        // Not `selectableProjects` directly: in Today the list hides quiet tasks, and stepping onto a
        // row that isn't on screen looks like the arrow key doing nothing.
        let ids = switcherOrder ?? arrowableIDs
        guard !ids.isEmpty else { return }
        let currentIndex = selectedProjectID.flatMap { ids.firstIndex(of: $0) } ?? 0
        let next = (currentIndex + delta + ids.count) % ids.count
        selectedProjectID = ids[next]
    }

    func toggleSelected() {
        guard let id = selectedProjectID else { return }
        engine.toggle(projectID: id)
    }
}

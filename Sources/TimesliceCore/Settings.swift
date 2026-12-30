import Foundation
#if canImport(Combine)
import Combine
#endif

/// Today vs All Time — the scope both the Mac's task list and the phone's toggle between.
///
/// In Core because both front-ends need it; it lived in the Mac's `AppState`, which the phone can't
/// reach.
public enum TimeScope: String, CaseIterable, Identifiable, Sendable {
    case today = "Today"
    case allTime = "All Time"
    public var id: String { rawValue }
}

/// User-configurable preferences, persisted in UserDefaults.
///
/// Named `AppSettings`, not `Settings`: SwiftUI already exports a `Settings` scene type, and once this
/// moved out of the app module into Core the bare name became ambiguous at every use site.
///
/// In Core rather than the Mac app target so the phone reads the SAME keys, defaults and
/// `nudgeConfig`. The iOS build previously hardcoded its own copies of the deep-block and nudge
/// thresholds, which meant Focus % and the nudge timings could silently disagree between devices.
@MainActor
public final class AppSettings: ObservableObject {
    private let defaults = UserDefaults.standard

    /// Minimum unbroken session length (seconds) that counts as a "deep block" for Focus %.
    /// SYNCED: it decides what counts as focused, so two devices with different values disagree
    /// about the same recorded day.
    /// Days of silence after which a task is treated as dormant. 0 turns it off.
    ///
    /// Dormancy is DERIVED, never stored: a task is dormant if nothing was tracked against it for this
    /// long, and the moment you track it again it isn't. That avoids a stored flag needing a background job
    /// to set it, a migration to add it, and a sync conflict when two devices disagree about when it went
    /// quiet.
    @Published public var dormantAfterDays: Int {
        didSet {
            defaults.set(dormantAfterDays, forKey: Keys.dormantAfterDays)
            publishSynced(Keys.dormantAfterDays, String(dormantAfterDays))
        }
    }

    @Published public var deepBlockMinutes: Int {
        didSet {
            defaults.set(deepBlockMinutes, forKey: Keys.deepBlockMinutes)
            publishSynced(Keys.deepBlockMinutes, String(deepBlockMinutes))
        }
    }

    /// A pause this short doesn't break a stretch of work.
    ///
    /// Pausing for a second correctly ends an interval — that row is a recorded fact. But nothing a
    /// person would call a break happened, and treating the gap as a wall credited 15m + a one-second
    /// pause + 15m with no focused time at all. 602 of the same-task gaps in this database are under a
    /// minute; bridging them moved 56 days of focus from 52.3% to 61.2% without changing a tracked hour.
    ///
    /// SYNCED, for the same reason as `deepBlockMinutes` written above: it changes what "focused"
    /// means, so two devices holding different values stop being comparable about the same day.
    @Published public var microPauseSeconds: Int {
        didSet {
            defaults.set(microPauseSeconds, forKey: Keys.microPauseSeconds)
            publishSynced(Keys.microPauseSeconds, String(microPauseSeconds))
        }
    }

    /// The values the micro-pause stepper walks. Not a linear step: the interesting range is the
    /// bottom — 602 of this database's same-task gaps are under a minute — so seconds need as much
    /// resolution as minutes, and a 5-second step would take sixty presses to reach the 5-minute
    /// ceiling. Shared so the phone offers the same choices.
    public static let microPauseLadder = [0, 5, 10, 15, 30, 60, 120, 180, 300]

    /// Label for the current tolerance: "Off", "30s", "2m".
    public var microPauseLabel: String {
        switch microPauseSeconds {
        case 0: return "Off"
        case ..<60: return "\(microPauseSeconds)s"
        default: return "\(microPauseSeconds / 60)m"
        }
    }

    public func steppedMicroPause(by delta: Int) -> Int {
        let ladder = Self.microPauseLadder
        let i = ladder.firstIndex(of: microPauseSeconds) ?? ladder.firstIndex { $0 >= microPauseSeconds } ?? 0
        return ladder[min(ladder.count - 1, max(0, i + delta))]
    }

    /// Minutes of accumulated work before suggesting a break (0 = off). Counts across tasks.
    /// SYNCED — it's a rule about the day, and two devices nagging on different cycles would each
    /// interrupt you at its own rhythm.
    @Published public var breakEveryMinutes: Int {
        didSet {
            defaults.set(breakEveryMinutes, forKey: Keys.breakEveryMinutes)
            publishSynced(Keys.breakEveryMinutes, String(breakEveryMinutes))
        }
    }

    /// How long you have to be away for it to count as a rest. Also the tolerance the break counter
    /// bridges: two minutes fetching water shouldn't wipe out half an hour of accrued work.
    @Published public var breakRestMinutes: Int {
        didSet {
            defaults.set(breakRestMinutes, forKey: Keys.breakRestMinutes)
            publishSynced(Keys.breakRestMinutes, String(breakRestMinutes))
        }
    }

    public var breakConfig: BreakPolicy.Config {
        .init(promptsEnabled: promptsEnabled, everyMinutes: breakEveryMinutes,
              restMinutes: breakRestMinutes)
    }

    /// The tolerances the aggregations need, as one value. They always travel together, and a call site
    /// that passed the threshold but forgot the tolerance would silently compute the old answer.
    public var focusRule: FocusRule {
        FocusRule(deepSeconds: deepBlockSeconds, blendSeconds: TimeInterval(microPauseSeconds))
    }

    /// Daily target hours (goal line on the daily-hours chart).
    /// Prompt "still working?" after a session has run this long (0 = off).
    ///
    /// SYNCED. It decides where an interval ends, so it's part of the data model rather than a local
    /// taste — one Mac left on 60 while another sat on 30 produced hour-long sessions that looked
    /// like the checkpoint was broken.
    @Published public var autoPauseMinutes: Int {
        didSet {
            defaults.set(autoPauseMinutes, forKey: Keys.autoPauseMinutes)
            publishSynced(Keys.autoPauseMinutes, String(autoPauseMinutes))
        }
    }

    /// Prompt "still paused?" after the current task has sat paused this long (0 = off).
    /// Catches the opposite mistake to `autoPauseMinutes`: forgetting to *un*pause after a break.
    @Published public var idleNudgeMinutes: Int {
        didSet {
            defaults.set(idleNudgeMinutes, forKey: Keys.idleNudgeMinutes)
            publishSynced(Keys.idleNudgeMinutes, String(idleNudgeMinutes))
        }
    }

    /// Master switch for every nudge — both directions. When false, nothing prompts, whatever
    /// the individual thresholds say. Sleep still pauses the timer (that protects the data);
    /// it just won't ask anything on wake.
    @Published public var promptsEnabled: Bool {
        didSet {
            defaults.set(promptsEnabled, forKey: Keys.promptsEnabled)
            publishSynced(Keys.promptsEnabled, promptsEnabled ? "1" : "0")
        }
    }

    /// Hours you're awake on a typical day — the denominator for "how much of my day did I
    /// actually use".
    ///
    /// Replaced the old "daily goal", which stopped meaning anything once everything gets tracked
    /// rather than just work: 4h against an 8h work target said nothing about the other 12 hours.
    /// Per-subject commitments are Budgets' job now.
    /// SYNCED: it's the denominator of "Tracked", so 4h of a 16h day and 4h of a 12h day are
    /// different claims about the same recorded time.
    @Published public var wakingHours: Double {
        didSet {
            defaults.set(wakingHours, forKey: Keys.wakingHours)
            publishSynced(Keys.wakingHours, String(wakingHours))
        }
    }

    public var wakingSeconds: TimeInterval { wakingHours * 3600 }

    /// A capture run can ask for a different waking day without touching your settings, so "what does the
    /// planner look like at 5h, or 24h" is answerable from a screenshot rather than by reasoning.
    static var wakingHoursOverride: Double? {
        guard let raw = ProcessInfo.processInfo.environment["TIMESLICE_WAKING_HOURS"],
              let hours = Double(raw), hours > 0 else { return nil }
        return hours
    }

    /// How far non-matching items fade while something is highlighted, as a percentage.
    /// 0 = no dimming at all (matches are picked out only by what tints), 90 = nearly invisible.
    /// SYNCED, though it's only cosmetic: a highlight that dims by 85% here and 40% there makes the
    /// same page read differently for no reason.
    @Published public var highlightDimPercent: Int {
        didSet {
            defaults.set(highlightDimPercent, forKey: Keys.highlightDimPercent)
            publishSynced(Keys.highlightDimPercent, String(highlightDimPercent))
        }
    }

    /// Opacity to draw non-matching items at.
    public var highlightDimOpacity: Double { 1 - Double(highlightDimPercent) / 100 }

    /// Sync is OFF unless a folder is chosen — the app stays local-first, no account, no network,
    /// for anyone who doesn't opt in. A folder inside Dropbox/iCloud Drive is all it takes.
    @Published public var syncFolderPath: String {
        didSet { defaults.set(syncFolderPath, forKey: Keys.syncFolderPath) }
    }

    /// Sync backend. Google Drive is the primary one — it needs no third-party app installed and
    /// is the only option that can reach an iPhone.
    public enum SyncMode: String {
        case off, googleDrive, folder
    }

    @Published public var syncMode: SyncMode {
        didSet { defaults.set(syncMode.rawValue, forKey: Keys.syncMode) }
    }

    /// What this device calls itself in the device list. Empty = derive from the machine.
    /// Google **iOS** OAuth client id, pasted by the user.
    ///
    /// Stored in UserDefaults rather than the Keychain on purpose: an installed app's client id is not
    /// a secret — it's readable from any copy of the binary — which is precisely why PKCE is required
    /// for this client type. The refresh token IS a secret and lives in the Keychain.
    @Published public var googleClientID: String {
        didSet {
            defaults.set(googleClientID, forKey: Keys.googleClientID)
            GoogleOAuth.clientIDOverride = googleClientID
        }
    }

    @Published public var deviceLabel: String {
        didSet { defaults.set(deviceLabel, forKey: Keys.deviceLabel) }
    }

    public var syncEnabled: Bool { syncMode != .off }

    public var syncFolderURL: URL? {
        guard syncEnabled else { return nil }
        return URL(fileURLWithPath: (syncFolderPath as NSString).expandingTildeInPath)
    }

    public var deepBlockSeconds: TimeInterval { TimeInterval(deepBlockMinutes * 60) }

    /// The nudge thresholds as the (unit-tested) policy type in TimesliceCore.
    public var nudgeConfig: NudgePolicy.Config {
        .init(promptsEnabled: promptsEnabled,
              sessionMinutes: autoPauseMinutes,
              pausedMinutes: idleNudgeMinutes)
    }

    public var autoPauseEnabled: Bool { nudgeConfig.sessionNudgeEnabled }
    public var autoPauseSeconds: TimeInterval { nudgeConfig.sessionSeconds }
    public var idleNudgeEnabled: Bool { nudgeConfig.pausedNudgeEnabled }
    public var idleNudgeSeconds: TimeInterval { nudgeConfig.pausedSeconds }

    public init() {
        dormantAfterDays = defaults.object(forKey: Keys.dormantAfterDays) as? Int ?? 30
        deepBlockMinutes = defaults.object(forKey: Keys.deepBlockMinutes) as? Int ?? 25
        // A capture run can render the page at another tolerance without touching your settings, the
        // same affordance `TIMESLICE_WAKING_HOURS` gives the Planner.
        if let raw = ProcessInfo.processInfo.environment["TIMESLICE_MICRO_PAUSE"], let v = Int(raw), v >= 0 {
            microPauseSeconds = v
        } else {
            microPauseSeconds = defaults.object(forKey: Keys.microPauseSeconds) as? Int ?? 60
        }
        autoPauseMinutes = defaults.object(forKey: Keys.autoPauseMinutes) as? Int ?? 60
        idleNudgeMinutes = defaults.object(forKey: Keys.idleNudgeMinutes) as? Int ?? 15
        breakEveryMinutes = defaults.object(forKey: Keys.breakEveryMinutes) as? Int ?? 30
        breakRestMinutes = defaults.object(forKey: Keys.breakRestMinutes) as? Int ?? 10
        promptsEnabled = defaults.object(forKey: Keys.promptsEnabled) as? Bool ?? true
        // A capture run can ask for a different waking day without touching your settings, so "what does
        // this look like at 5h, or 24h" is answerable from a screenshot rather than by reasoning.
        if let hours = Self.wakingHoursOverride {
            wakingHours = hours
        } else {
            wakingHours = defaults.object(forKey: Keys.wakingHours) as? Double ?? 16
        }
        highlightDimPercent = defaults.object(forKey: Keys.highlightDimPercent) as? Int ?? 85
        // A sandbox run can point both instances at one folder without touching real settings.
        deviceLabel = defaults.string(forKey: Keys.deviceLabel) ?? ""
        googleClientID = defaults.string(forKey: Keys.googleClientID) ?? ""
        syncFolderPath = ProcessInfo.processInfo.environment["TIMESLICE_SYNC_FOLDER"]
            ?? defaults.string(forKey: Keys.syncFolderPath) ?? ""
        // A sandbox run forces folder mode so two local instances can pair without OAuth.
        if ProcessInfo.processInfo.environment["TIMESLICE_SYNC_DRIVE"] == "1" {
            syncMode = .googleDrive
        } else if ProcessInfo.processInfo.environment["TIMESLICE_SYNC_FOLDER"] != nil {
            syncMode = .folder
        } else {
            syncMode = SyncMode(rawValue: defaults.string(forKey: Keys.syncMode) ?? "") ?? .off
        }
        // After every stored property is initialised: publishing the client id into `GoogleOAuth` is
        // what lets anything reading `GoogleOAuth.clientID` at launch — `isConfigured`, the sync
        // controller — see a value the user pasted on a previous run.
        GoogleOAuth.clientIDOverride = googleClientID
    }

    // MARK: - Sync

    /// The store, once it exists. Weak isn't needed — `AppState` owns it and outlives this — but the
    /// reference is optional because `Settings` is built before the database is opened.
    private var store: IntervalStore?
    /// Set while adopting a peer's value, so writing it back doesn't stamp a NEW timestamp on it and
    /// beat the peer's edit forever — a feedback loop that would make the two devices fight.
    private var isAdopting = false

    /// Called once the store is open. Seeds any synced key the database hasn't seen, so a first run
    /// on this build joins in with the values already configured here rather than with nothing.
    public func attach(store: IntervalStore) {
        self.store = store
        // Seeded at the EPOCH, not now. Sync keeps the newest value, so a seed stamped with the current
        // time beat every real choice made earlier on another device: when `dormantAfterDays` first became
        // synced, the first device to attach seeded its default 30 and overwrote the 10 the owner had set
        // three weeks before, everywhere. A seed is only a placeholder; anything a person actually chose
        // must outrank it.
        for (key, value) in syncedValues() where (try? store.settingValue(key)) ?? nil == nil {
            try? store.setSetting(key, value: value, at: Date(timeIntervalSince1970: 0))
        }
        adoptSyncedSettings()
    }

    private func syncedValues() -> [(String, String)] {
        [(Keys.autoPauseMinutes, String(autoPauseMinutes)),
         (Keys.idleNudgeMinutes, String(idleNudgeMinutes)),
         (Keys.promptsEnabled, promptsEnabled ? "1" : "0"),
         (Keys.deepBlockMinutes, String(deepBlockMinutes)),
         (Keys.microPauseSeconds, String(microPauseSeconds)),
         (Keys.breakEveryMinutes, String(breakEveryMinutes)),
         (Keys.breakRestMinutes, String(breakRestMinutes)),
         (Keys.dormantAfterDays, String(dormantAfterDays)),
         (Keys.wakingHours, String(wakingHours)),
         (Keys.highlightDimPercent, String(highlightDimPercent))]
    }

    private func publishSynced(_ key: String, _ value: String) {
        guard !isAdopting, let store else { return }
        try? store.setSetting(key, value: value)
    }

    /// Take on whatever the store holds — called after a merge, when a peer's newer value has landed.
    public func adoptSyncedSettings() {
        guard let store else { return }
        isAdopting = true
        defer { isAdopting = false }
        if let row = (try? store.settingValue(Keys.autoPauseMinutes)) ?? nil,
           let n = Int(row.value), n != autoPauseMinutes {
            autoPauseMinutes = n
        }
        if let row = (try? store.settingValue(Keys.idleNudgeMinutes)) ?? nil,
           let n = Int(row.value), n != idleNudgeMinutes {
            idleNudgeMinutes = n
        }
        if let row = (try? store.settingValue(Keys.promptsEnabled)) ?? nil {
            let on = row.value == "1"
            if on != promptsEnabled { promptsEnabled = on }
        }
        if let row = (try? store.settingValue(Keys.deepBlockMinutes)) ?? nil,
           let n = Int(row.value), n != deepBlockMinutes {
            deepBlockMinutes = n
        }
        if let row = (try? store.settingValue(Keys.breakEveryMinutes)) ?? nil,
           let n = Int(row.value), n != breakEveryMinutes {
            breakEveryMinutes = n
        }
        if let row = (try? store.settingValue(Keys.breakRestMinutes)) ?? nil,
           let n = Int(row.value), n != breakRestMinutes {
            breakRestMinutes = n
        }
        // The capture override wins, or `MICROPAUSE=0 scripts/shot.sh` would render your real setting.
        if ProcessInfo.processInfo.environment["TIMESLICE_MICRO_PAUSE"] == nil,
           let row = (try? store.settingValue(Keys.microPauseSeconds)) ?? nil,
           let n = Int(row.value), n != microPauseSeconds {
            microPauseSeconds = n
        }
        // The capture override wins over the stored value: adopting from the database put the real 14h
        // straight back, so `WAKING=5 scripts/shot.sh` silently rendered the ordinary page.
        if let row = (try? store.settingValue(Keys.dormantAfterDays)) ?? nil,
           let n = Int(row.value), n != dormantAfterDays {
            dormantAfterDays = n
        }
        if Self.wakingHoursOverride == nil,
           let row = (try? store.settingValue(Keys.wakingHours)) ?? nil,
           let n = Double(row.value), n != wakingHours {
            wakingHours = n
        }
        if let row = (try? store.settingValue(Keys.highlightDimPercent)) ?? nil,
           let n = Int(row.value), n != highlightDimPercent {
            highlightDimPercent = n
        }
    }

    private enum Keys {
        static let deepBlockMinutes = "deepBlockMinutes"
        static let microPauseSeconds = "microPauseSeconds"
        static let breakEveryMinutes = "breakEveryMinutes"
        static let breakRestMinutes = "breakRestMinutes"
        static let dormantAfterDays = "dormantAfterDays"
        static let autoPauseMinutes = "autoPauseMinutes"
        static let idleNudgeMinutes = "idleNudgeMinutes"
        static let promptsEnabled = "promptsEnabled"
        static let wakingHours = "wakingHours"
        static let highlightDimPercent = "highlightDimPercent"
        static let syncFolderPath = "syncFolderPath"
        static let syncMode = "syncMode"
        static let deviceLabel = "deviceLabel"
        static let googleClientID = "googleClientID"
    }
}

import Foundation
import TimesliceCore

/// Everything the phone can change that isn't the timer: what `TaskDetailSheet`, `SettingsSheet`,
/// `BudgetEditorSheet`, `TagEditorSheet` and `FeedbackScreen` do to the store.
///
/// Queued like any other tap, so all of it works offline. New rows are named by the phone before they
/// exist here; `aliases` maps that name to the row's real uid, for taps queued behind the one that made it.
extension WebTimer {

    /// True when `tap` was one of ours. A tap about something deleted meanwhile does nothing.
    func applyEdit(_ tap: Tap, at: Date, now: Date) throws -> Bool {
        let when = min(at, now)
        func row(_ table: String, _ uid: String?) throws -> Int64? {
            try uid.flatMap { try store.localID(table: table, uid: real($0)) }
        }
        let name = (tap.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch tap.type {
        case "delete":
            guard let id = try row("projects", tap.task) else { return true }
            if try store.openInterval()?.projectID == id {
                try TimerReplay.apply(.init(taskID: nil, at: at), to: store, now: now)
            }
            deselect(tap.task)
            try store.deleteProject(id: id)
        case "setColor":
            guard let id = try row("projects", tap.task), let hex = tap.value, Palette.colors.contains(hex)
            else { return true }
            try store.setProjectColor(id: id, colorHex: hex)
        case "setGroup":
            guard let id = try row("projects", tap.task) else { return true }
            let group = try row("task_projects", tap.project)
            // A project deleted elsewhere is not a request for Inbox.
            guard tap.project == nil || group != nil else { return true }
            try store.setTaskProject(taskID: id, taskProjectID: group)
        case "addGroup":
            guard let uid = tap.project, !name.isEmpty else { return true }
            let id = try store.upsertTaskProject(
                name: String(name.prefix(200)),
                colorHex: Palette.color(forIndex: try store.listTaskProjects().count))
            try alias(uid, to: store.uid(table: "task_projects", id: id))
        case "setting":
            guard let key = tap.key, let value = tap.value.flatMap({ Self.accepted(key, $0) }),
                  (try store.settingValue(key))?.updatedAt ?? 0 < when.timeIntervalSince1970 else { return true }
            try store.setSetting(key, value: value, at: when)
        case "deviceLabel":
            try rename(device: String(name.prefix(60)))
        case "addTag":
            guard let uid = tap.tag, !name.isEmpty else { return true }
            let id = try store.upsertTag(name: String(name.prefix(200)),
                                         colorHex: Palette.color(forIndex: try store.listTags().count))
            try alias(uid, to: store.uid(table: "tags", id: id))
        case "renameTag":
            guard let id = try row("tags", tap.tag), !name.isEmpty else { return true }
            try store.renameTag(id: id, name: String(name.prefix(200)))
        case "deleteTag":
            if let id = try row("tags", tap.tag) { try store.deleteTag(id: id) }
        case "tagProject":
            guard let tag = try row("tags", tap.tag), let group = try row("task_projects", tap.project)
            else { return true }
            if tap.on == true { try store.addTag(tag, to: .project(group)) }
            else { try store.removeTag(tag, from: .project(group)) }
        case "setTarget":
            guard let seconds = tap.seconds, (1800...720_000).contains(seconds),
                  let direction = tap.key.flatMap(Target.Direction.init(rawValue:)),
                  let period = tap.value.flatMap(Target.Period.init(rawValue:)), period != .once else { return true }
            let subject: TargetSubject
            if let id = try row("projects", tap.task) { subject = .task(id) }
            else if let id = try row("task_projects", tap.project) { subject = .project(id) }
            else if let id = try row("tags", tap.tag) { subject = .tag(id) }
            else { return true }
            try store.setTarget(subject: subject, seconds: seconds, direction: direction, period: period)
        case "addNote":
            guard let uid = tap.note, let id = try store.addFeedback(
                String((tap.name ?? "").prefix(20_000)),
                platform: tap.value.flatMap(FeedbackPlatform.init(rawValue:)), at: when) else { return true }
            try alias(uid, to: store.feedbackUID(id: id))
        case "editNote":
            if let id = try row("feedback", tap.note) { try store.updateFeedback(id: id, text: String((tap.name ?? "").prefix(20_000))) }
        case "tagNote":
            if let id = try row("feedback", tap.note) {
                try store.setFeedbackPlatform(id: id, tap.value.flatMap(FeedbackPlatform.init(rawValue:)))
            }
        case "resolveNote":
            if let id = try row("feedback", tap.note) { try store.setFeedbackResolved(id: id, resolved: tap.on == true, at: when) }
        case "deleteNote":
            if let id = try row("feedback", tap.note) { try store.deleteFeedback(id: id) }
        case "addShot":
            guard let id = try row("feedback", tap.note), let data = tap.value.flatMap({ Data(base64Encoded: $0) }),
                  data.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return true }
            try store.addAttachment(toFeedback: id, png: data, at: when)
        case "deleteShot":
            if let id = try row("feedback_attachments", tap.value) { try store.deleteAttachment(id: id) }
        default:
            return false
        }
        return true
    }

    /// The value as `AppSettings` would store it, or nil for a key or number its steppers can't reach.
    static func accepted(_ key: String, _ value: String) -> String? {
        let ranges: [String: ClosedRange<Int>] = [
            "wakingHours": 4...24, "deepBlockMinutes": 5...120, "dormantAfterDays": 0...365, "promptsEnabled": 0...1,
            "autoPauseMinutes": 0...240, "idleNudgeMinutes": 0...120, "breakEveryMinutes": 0...240, "breakRestMinutes": 1...60,
        ]
        guard let n = Int(value) else { return nil }
        if key == "microPauseSeconds" { return [0, 5, 10, 15, 30, 60, 120, 180, 300].contains(n) ? value : nil }
        guard ranges[key]?.contains(n) == true else { return nil }
        return key == "wakingHours" ? String(Double(n)) : String(n)
    }

    struct Settings: Encodable {
        let wakingHours: Int, deepBlockMinutes: Int, microPauseSeconds: Int, dormantAfterDays: Int
        let promptsEnabled: Int, autoPauseMinutes: Int, idleNudgeMinutes: Int, breakEveryMinutes: Int, breakRestMinutes: Int
    }

    /// The defaults are `AppSettings`'.
    var settings: Settings {
        .init(wakingHours: Int(setting("wakingHours", default: 16.0)), deepBlockMinutes: setting("deepBlockMinutes", default: 25),
              microPauseSeconds: setting("microPauseSeconds", default: 60), dormantAfterDays: setting("dormantAfterDays", default: 30),
              promptsEnabled: setting("promptsEnabled", default: 1), autoPauseMinutes: setting("autoPauseMinutes", default: 60),
              idleNudgeMinutes: setting("idleNudgeMinutes", default: 15), breakEveryMinutes: setting("breakEveryMinutes", default: 30),
              breakRestMinutes: setting("breakRestMinutes", default: 10))
    }

    struct Note: Encodable {
        struct Shot: Encodable { let uid: String, ready: Bool }
        let uid: String
        /// The number a note is called, the same on every device.
        let number: Int64
        let text: String, at: Double
        let open: Bool
        let platform: String?, device: String?
        let shots: [Shot]
    }

    func notes() throws -> [Note] {
        try locked {
            let labels = try store.deviceLabels(), shots = try store.attachmentsByFeedbackUID()
            return try store.listFeedback().compactMap { n in
                guard let uid = try store.feedbackUID(id: n.id) else { return nil }
                return Note(uid: uid, number: n.seq, text: n.text, at: n.createdAt.timeIntervalSince1970, open: n.isOpen,
                            platform: n.platform?.rawValue,
                            device: labels.count > 1 ? n.deviceID.flatMap { labels[$0] } : nil,
                            shots: (shots[uid] ?? []).map { .init(uid: $0.uid, ready: $0.hasLocalFile) })
            }
        }
    }

    func shot(_ uid: String) -> Data? {
        guard UUID(uuidString: uid) != nil else { return nil }
        return locked { try? Data(contentsOf: store.fileURL(forAttachment: uid)) }
    }

    /// Notes' pictures travel apart from the payload. A failure only leaves one for the next cycle.
    func transferShots(_ transport: SyncTransport) {
        for shot in locked({ try? store.attachmentsNeedingUpload() }) ?? [] {
            guard let data = self.shot(shot.uid), (try? transport.putBlob(name: shot.blobName, data: data)) != nil
            else { continue }
            locked { try? store.markAttachmentUploaded(uid: shot.uid) }
        }
        for shot in locked({ try? store.attachmentsMissingBytes() }) ?? [] {
            // The manifest row can arrive before the picture does.
            guard let data = try? transport.fetchBlob(name: shot.blobName), !data.isEmpty else { continue }
            locked { try? store.storeAttachmentBytes(uid: shot.uid, png: data) }
        }
    }
}

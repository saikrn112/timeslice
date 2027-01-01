import Foundation
import TimesliceCore

/// Keeps `iphone-cloud` in step with the other devices, the same cycle the phone and the Macs run:
/// publish, merge everyone else, settle who holds the timer, republish the marker.
final class SyncLoop: @unchecked Sendable {
    private let timer: WebTimer
    private let google: GoogleSession
    private let folder: FolderSyncTransport?
    private let wake = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var last: Date?
    private var error: String?
    /// Only touched on the sync thread.
    private var published: (body: Data, at: Date)?
    private var merged: Set<Data> = []
    private lazy var drive = DriveSyncTransport(api: DriveAPI(token: { [google] in try await google.token() }))

    /// `folder` replaces Drive with a directory, for testing two devices on one machine.
    init(timer: WebTimer, google: GoogleSession, folder: URL?) throws {
        self.timer = timer
        self.google = google
        self.folder = try folder.map { try FolderSyncTransport(root: $0) }
    }

    var status: WebTimer.Snapshot.Sync {
        lock.lock()
        defer { lock.unlock() }
        return .init(configured: folder != nil || GoogleSession.isConfigured,
                     signedIn: folder != nil || google.isSignedIn,
                     last: last?.timeIntervalSince1970, error: error)
    }

    /// Sync now rather than at the next poll.
    func kick() { wake.signal() }

    func start() {
        // A thread of its own: `DriveSyncTransport` blocks, and refuses to run on the main one.
        Thread.detachNewThread { [self] in
            while true {
                cycle()
                _ = wake.wait(timeout: .now() + (timer.isActive ? 15 : 60))
                while wake.wait(timeout: .now()) == .success {}
            }
        }
    }

    private func cycle() {
        guard status.signedIn else { return }
        do {
            try sync(folder ?? drive)
            note(error: nil)
        } catch {
            if case DriveAPI.DriveError.notAuthorized = error {
                Task { await google.dropAccess() }
            }
            let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            print("[timeslice] sync failed: \(text)")
            note(error: text)
        }
    }

    private func note(error: String?) {
        lock.lock()
        defer { lock.unlock() }
        self.error = error
        if error == nil { last = Date() }
    }

    private func sync(_ transport: SyncTransport) throws {
        let id = WebTimer.deviceID
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        // The payload is the whole history. Re-uploading it every 15 seconds unchanged is pointless, so
        // compare without its timestamp and refresh it occasionally.
        var payload = try timer.payload()
        let stamp = payload.writtenAt
        payload.writtenAt = 0
        let body = try encoder.encode(payload)
        if published?.body != body || Date().timeIntervalSince(published?.at ?? .distantPast) > 600 {
            payload.writtenAt = stamp
            try transport.put(payload: try encoder.encode(payload), deviceID: id)
            published = (body, Date())
            // Our own rows changed, so an unchanged peer may overlap them now: merge everyone again.
            merged = []
        }

        var seen: Set<Data> = []
        for data in try transport.fetchOthers(excluding: id) {
            seen.insert(data)
            guard !merged.contains(data),
                  let remote = try? JSONDecoder().decode(SyncPayload.self, from: data) else { continue }
            try timer.merge(remote)
        }
        merged = seen
        timer.transferShots(transport)

        var markers: [RunningMarker] = []
        var observedAt: [String: Date] = [:]
        for entry in try transport.fetchOtherRunningWithTimes(excluding: id) {
            guard let marker = try? JSONDecoder().decode(RunningMarker.self, from: entry.data) else { continue }
            markers.append(marker)
            // One server clock beats trusting each device's.
            if let modified = entry.modified { observedAt[marker.deviceID] = modified }
        }
        try timer.settleTakeover(markers, observedAt: observedAt)
        try transport.putRunning(try timer.marker().map { try encoder.encode($0) }, deviceID: id)
    }
}

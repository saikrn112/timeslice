import Foundation
import TimesliceCore

// The web version of Timeslice, one more synced device called `iphone-cloud`. See scripts/server/README.md.

setvbuf(stdout, nil, _IOLBF, 0)
let env = ProcessInfo.processInfo.environment
let database = TimeslicePaths.defaultDatabaseURL()
let dataDirectory = database.deletingLastPathComponent()
let web = URL(fileURLWithPath: env["TIMESLICE_WEB_DIR"] ?? "web").standardizedFileURL
let version = env["TIMESLICE_VERSION"].flatMap { $0.isEmpty ? nil : $0 } ?? "dev"
/// The Tailscale account allowed in. Empty refuses everyone, so a missing setting can't mean "open".
let owner = (env["TIMESLICE_OWNER"] ?? "").lowercased()
let base = "/timeslice"

let timer: WebTimer
let google = GoogleSession(directory: dataDirectory)
let sync: SyncLoop
let push: WebPush
let nudges: Nudges
do {
    timer = try WebTimer(databaseURL: database)
    sync = try SyncLoop(timer: timer, google: google,
                        folder: env["TIMESLICE_SYNC_FOLDER"].map { URL(fileURLWithPath: $0) })
    push = try WebPush(directory: dataDirectory)
    nudges = Nudges(timer: timer, push: push)
} catch {
    print("[timeslice] couldn't open \(database.path): \(error)")
    exit(1)
}
timer.onChange = { sync.kick() }

func state() -> HTTPResponse {
    do { return .json(try timer.snapshot(sync: sync.status, version: version)) }
    catch { return .error(500, "\(error)") }
}

final class Box<T>: @unchecked Sendable { var value: Result<T, Error>? }

/// Run async work from a request thread.
func wait<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
    let box = Box<T>(), done = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.value = .success(try await work()) } catch { box.value = .failure(error) }
        done.signal()
    }
    done.wait()
    return box.value!
}

func message(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? "\(error)" }

func api(_ request: HTTPRequest, _ path: String) -> HTTPResponse {
    switch (request.method, path) {
    case ("GET", "/api/state"):
        timer.travel(to: request.query["tz"])
        return state()
    case ("GET", "/api/metrics"):
        guard let unit = RangeUnit(rawValue: request.query["unit"] ?? "D") else { return .error(400, "unknown range") }
        do {
            return .json(try timer.metrics(unit: unit, at: request.query["at"].flatMap(Double.init),
                                           timeZone: request.query["tz"]))
        } catch { return .error(500, message(error)) }
    case ("POST", "/api/taps"):
        guard let batch = try? JSONDecoder().decode(WebTimer.Batch.self, from: request.body)
        else { return .error(400, "unreadable taps") }
        do { try timer.apply(batch) } catch { return .error(500, message(error)) }
        return state()
    case ("GET", "/api/push"):
        struct Answer: Encodable { let key: String, armed: [Nudges.Nudge], last: Nudges.Nudge? }
        let now = nudges.current
        return .json(Answer(key: push.publicKey, armed: now.armed, last: now.last))
    case ("POST", "/api/push"):
        guard let phone = try? JSONDecoder().decode(WebPush.Subscription.self, from: request.body), push.add(phone)
        else { return .error(400, "This browser's notifications aren't supported") }
        return .json(["ok": true])
    case ("GET", "/api/notes"):
        do { return .json(try timer.notes()) } catch { return .error(500, message(error)) }
    case ("GET", "/api/shot"):
        guard let data = timer.shot(request.query["uid"] ?? "") else { return .error(404, "not found") }
        return HTTPResponse(type: "image/png", body: data, headers: ["Cache-Control": "private, max-age=31536000, immutable"])
    case ("POST", "/api/google/signout"):
        _ = wait { await google.signOut() }
        return state()
    case ("POST", "/api/sync"):
        sync.kick()
        return state()
    case ("POST", "/api/google/begin"):
        switch wait({ try await google.begin().absoluteString }) {
        case .success(let url): return .json(["url": url])
        case .failure(let error): return .error(400, message(error))
        }
    case ("POST", "/api/google/finish"):
        guard let sent = try? JSONDecoder().decode([String: String].self, from: request.body),
              let address = sent["address"] else { return .error(400, "no address") }
        switch wait({ try await google.finish(address: address) }) {
        case .success: sync.kick(); return state()
        case .failure(let error): return .error(400, message(error))
        }
    default:
        return .error(404, "not found")
    }
}

let types = ["html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8",
             "css": "text/css; charset=utf-8", "png": "image/png", "webmanifest": "application/manifest+json"]

/// The app's own files, all in one flat folder, so a name with a slash or a leading dot is never served.
func file(_ path: String) -> HTTPResponse {
    let name = path == "/" || path.isEmpty ? "index.html" : String(path.dropFirst())
    guard !name.contains("/"), !name.hasPrefix("."), let type = types[(name as NSString).pathExtension],
          var body = try? Data(contentsOf: web.appendingPathComponent(name)) else { return .error(404, "not found") }
    // The version inside these two files is what makes a phone notice a new build.
    if name == "sw.js" || name == "app.js" {
        body = Data(String(decoding: body, as: UTF8.self)
            .replacingOccurrences(of: "__VERSION__", with: version).utf8)
    }
    return HTTPResponse(type: type, body: body, headers: ["Cache-Control": "no-cache"])
}

let server = HTTPServer { request in
    // Tailscale Serve may or may not strip the mount path, depending on how it was set up.
    var path = request.path
    if path == base || path.hasPrefix(base + "/") { path = String(path.dropFirst(base.count)) }
    if path == "/healthz" { return .json(["version": version]) }

    guard !owner.isEmpty, request.headers["tailscale-user-login"]?.lowercased() == owner
    else { return .error(403, "This Timeslice belongs to another Tailscale account") }
    // Identity comes from the network, so any website open in the same browser could post here unless
    // refused. JSON can't be sent cross-site without a preflight, which is never answered.
    if request.method != "GET" {
        let site = request.headers["sec-fetch-site"] ?? "none"
        guard request.headers["content-type"]?.hasPrefix("application/json") == true,
              site == "same-origin" || site == "none" else { return .error(403, "cross-site request refused") }
    }
    return path.hasPrefix("/api/") ? api(request, path) : file(path)
}

let port = env["TIMESLICE_PORT"].flatMap(UInt16.init) ?? 8790
if owner.isEmpty { print("[timeslice] TIMESLICE_OWNER is not set, so every request will be refused") }
print("[timeslice] \(version) on 127.0.0.1:\(port), data in \(dataDirectory.path)")
sync.start()
nudges.start()
do { try server.run(port: port) } catch { print("[timeslice] \(error)"); exit(1) }

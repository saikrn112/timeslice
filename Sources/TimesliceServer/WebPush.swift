import Crypto
import Foundation
import TimesliceCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Notifications to the phone's Home Screen app: Web Push, encrypted per RFC 8291 and signed per RFC 8292.
///
/// The signing key is made here on first use and never leaves this folder. Apple's service carries the
/// message but can't read it.
final class WebPush: @unchecked Sendable {
    struct Subscription: Codable, Equatable {
        struct Keys: Codable, Equatable { let p256dh: String, auth: String }
        let endpoint: String
        let keys: Keys
    }

    private let lock = NSLock()
    private let key: P256.Signing.PrivateKey
    private let listURL: URL
    private var list: [Subscription]
    /// Only the nudge thread reads this. Apple asks for a token to be reused for at least an hour.
    private var tokens: [String: (text: String, made: Date)] = [:]
    private static let services = ["push.apple.com", "fcm.googleapis.com", "push.services.mozilla.com", "notify.windows.com"]

    init(directory: URL) throws {
        let keyURL = directory.appendingPathComponent("push-key")
        if let saved = try? Data(contentsOf: keyURL) { key = try .init(rawRepresentation: saved) }
        else {
            key = .init()
            guard FileManager.default.createFile(atPath: keyURL.path, contents: key.rawRepresentation,
                                                 attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
        }
        listURL = directory.appendingPathComponent("push-phones.json")
        list = (try? JSONDecoder().decode([Subscription].self, from: Data(contentsOf: listURL))) ?? []
    }

    /// What a browser needs to subscribe to us and nobody else.
    var publicKey: String { Self.encode(key.publicKey.x963Representation) }

    /// False for an address that isn't a browser maker's push service: we would be posting to it.
    func add(_ phone: Subscription) -> Bool {
        guard let url = URLComponents(string: phone.endpoint), let host = url.host,
              url.scheme == "https" && Self.services.contains(where: { host == $0 || host.hasSuffix("." + $0) })
                || ProcessInfo.processInfo.environment["TIMESLICE_PUSH_TEST"] == "1" && host == "127.0.0.1",
              Self.decode(phone.keys.p256dh)?.count == 65, Self.decode(phone.keys.auth)?.count == 16 else { return false }
        change { $0 = Array(($0.filter { $0.endpoint != phone.endpoint } + [phone]).suffix(5)) }
        return true
    }

    private func change(_ body: (inout [Subscription]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&list)
        FileManager.default.createFile(atPath: listURL.path, contents: try? JSONEncoder().encode(list),
                                       attributes: [.posixPermissions: 0o600])
    }

    /// Blocks until every phone's service has answered. `topic` makes a newer one replace an undelivered older one.
    func send(_ message: Data, topic: String) {
        lock.lock()
        let phones = list
        lock.unlock()
        for phone in phones {
            do {
                let status = try post(message, to: phone, topic: topic)
                print("[timeslice] \(topic) notification: \(status)")
                // The phone dropped it: the icon was removed or notifications were turned off.
                if status == 404 || status == 410 { change { $0.removeAll { $0.endpoint == phone.endpoint } } }
            } catch { print("[timeslice] \(topic) notification failed: \(error)") }
        }
    }

    private func post(_ message: Data, to phone: Subscription, topic: String) throws -> Int {
        guard let url = URL(string: phone.endpoint) else { return 410 }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = try encrypt(message, for: phone)
        for (name, value) in ["Content-Encoding": "aes128gcm", "Content-Type": "application/octet-stream",
                              "TTL": "3600", "Urgency": "high", "Topic": topic,
                              "Authorization": "vapid t=\(try token(for: url)), k=\(publicKey)"] {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let ready = request
        let status = wait { (try await DriveAPI.defaultSession.data(for: ready).1 as? HTTPURLResponse)?.statusCode ?? 0 }
        return try status.get()
    }

    private func token(for url: URL) throws -> String {
        let origin = "\(url.scheme!)://\(url.host!)" + (url.port.map { ":\($0)" } ?? "")
        if let held = tokens[origin], held.made.timeIntervalSinceNow > -21_600 { return held.text }
        let claims: [String: Any] = ["aud": origin, "exp": Int(Date().timeIntervalSince1970) + 43_200,
                                     "sub": "mailto:timeslice@example.com"]
        let head = Self.encode(Data(#"{"typ":"JWT","alg":"ES256"}"#.utf8))
        let body = head + "." + Self.encode(try JSONSerialization.data(withJSONObject: claims))
        let text = body + "." + Self.encode(try key.signature(for: Data(body.utf8)).rawRepresentation)
        tokens[origin] = (text, Date())
        return text
    }

    private func encrypt(_ message: Data, for phone: Subscription) throws -> Data {
        guard let theirs = Self.decode(phone.keys.p256dh), let auth = Self.decode(phone.keys.auth)
        else { throw CocoaError(.coderInvalidValue) }
        let once = P256.KeyAgreement.PrivateKey(), mine = once.publicKey.x963Representation
        let shared = try once.sharedSecretFromKeyAgreement(with: .init(x963Representation: theirs))
        let input = shared.hkdfDerivedSymmetricKey(using: Crypto.SHA256.self, salt: auth,
                                                   sharedInfo: Data("WebPush: info\0".utf8) + theirs + mine, outputByteCount: 32)
        let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        func derive(_ label: String, _ count: Int) -> SymmetricKey {
            HKDF<Crypto.SHA256>.deriveKey(inputKeyMaterial: input, salt: salt,
                                          info: Data("Content-Encoding: \(label)\0".utf8), outputByteCount: count)
        }
        let nonce = try AES.GCM.Nonce(data: derive("nonce", 12).withUnsafeBytes { Data($0) })
        let sealed = try AES.GCM.seal(message + [2], using: derive("aes128gcm", 16), nonce: nonce)   // 2 marks the last record
        return salt + [0, 0, 16, 0, UInt8(mine.count)] + mine + sealed.ciphertext + sealed.tag
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private static func decode(_ text: String) -> Data? {
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }
}

import Foundation
import TimesliceCore

/// The server's own Google sign-in, using the same Desktop OAuth client as the Macs.
///
/// It has to be the same Google Cloud project, because `appDataFolder` is separate for each one. The box
/// has no browser, so consent happens in any browser that has the web app open: Google redirects that
/// browser to 127.0.0.1, which fails to load, and the address it failed on carries the code. Pasting it
/// back finishes the sign-in, with PKCE and `state` checked here.
actor GoogleSession {
    enum Failure: LocalizedError {
        case notConfigured, notSignedIn, notStarted, wrongAddress, declined(String), refused(String)
        var errorDescription: String? {
            switch self {
            case .notConfigured: return "No Google client on the server. Copy ~/.config/timeslice/env from the Mac"
            case .notSignedIn: return "Not signed in to Google"
            case .notStarted: return "Open the Google page first, then paste the address"
            case .wrongAddress: return "That isn't the address Google sent you to. It starts with http://127.0.0.1"
            case .declined(let why): return "Google declined: \(why)"
            case .refused(let why): return "Google refused the sign-in: \(why)"
            }
        }
    }

    private let tokenURL: URL
    private var pending: (pkce: GoogleOAuth.PKCE, state: String)?
    private var access: (token: String, expires: Date)?
    private static let redirect = GoogleOAuth.Redirect.loopback(port: 53682)

    init(directory: URL) { tokenURL = directory.appendingPathComponent("google-token.json") }

    static var isConfigured: Bool { !GoogleOAuth.clientID.isEmpty && !GoogleOAuth.clientSecret.isEmpty }

    nonisolated var isSignedIn: Bool { FileManager.default.fileExists(atPath: tokenURL.path) }

    func begin() throws -> URL {
        guard Self.isConfigured else { throw Failure.notConfigured }
        let attempt = (pkce: GoogleOAuth.PKCE(), state: UUID().uuidString)
        pending = attempt
        return GoogleOAuth.authorizationURL(pkce: attempt.pkce, redirect: Self.redirect, state: attempt.state)
    }

    func finish(address: String) async throws {
        guard let pending else { throw Failure.notStarted }
        guard let url = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.host == "127.0.0.1", let query = url.percentEncodedQuery else { throw Failure.wrongAddress }
        let parsed = GoogleOAuth.parseRedirect(requestLine: "GET /?\(query) HTTP/1.1")
        if let error = parsed.error { throw Failure.declined(error) }
        guard parsed.state == pending.state, let code = parsed.code else { throw Failure.wrongAddress }
        let root = try await exchange(GoogleOAuth.tokenRequestBody(code: code, pkce: pending.pkce,
                                                                   redirect: Self.redirect))
        guard let refresh = root["refresh_token"] as? String else { throw Failure.refused("no refresh token") }
        // Created 0600 before the secret goes in, never readable in between.
        let data = try JSONEncoder().encode(["refresh_token": refresh])
        try? FileManager.default.removeItem(at: tokenURL)
        guard FileManager.default.createFile(atPath: tokenURL.path, contents: data,
                                             attributes: [.posixPermissions: 0o600])
        else { throw Failure.refused("couldn't save the sign-in") }
        self.pending = nil
        remember(root)
    }

    func token() async throws -> String {
        if let access, access.expires > Date() { return access.token }
        guard let data = try? Data(contentsOf: tokenURL),
              let refresh = try? JSONDecoder().decode([String: String].self, from: data)["refresh_token"]
        else { throw Failure.notSignedIn }
        do {
            let root = try await exchange(GoogleOAuth.refreshRequestBody(refreshToken: refresh))
            remember(root)
            guard let access else { throw Failure.refused("no access token") }
            return access.token
        } catch Failure.refused(let detail) where detail.contains("invalid_grant") {
            // The one answer that means the token is dead. Anything else keeps it: the Mac was once signed
            // out every few hours by treating a network blip as a refusal.
            try? FileManager.default.removeItem(at: tokenURL)
            throw Failure.notSignedIn
        }
    }

    func signOut() {
        try? FileManager.default.removeItem(at: tokenURL)
        access = nil
    }

    /// Drive said 401: get a fresh access token next time.
    func dropAccess() { access = nil }

    private func remember(_ root: [String: Any]) {
        guard let token = root["access_token"] as? String else { return }
        access = (token, Date().addingTimeInterval(((root["expires_in"] as? Double) ?? 3600) - 60))
    }

    private func exchange(_ body: Data) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: GoogleOAuth.tokenEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await DriveAPI.defaultSession.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.refused(String(decoding: data.prefix(200), as: UTF8.self))
        }
        return root
    }
}

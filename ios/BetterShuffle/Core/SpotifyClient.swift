import CryptoKit
import Foundation
import Security

struct SpotifyError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { "Spotify error \(status): \(message)" }
}

struct PlaylistSummary: Identifiable, Hashable {
    let id: String
    let name: String
    let uri: String
    let ownerID: String
    let collaborative: Bool
}

struct PlayEvent {
    let track: Track
    let playedAt: Date
    let contextURI: String?
}

struct PlaybackInfo {
    let isPlaying: Bool
    let contextURI: String?
    let track: Track?
}

// MARK: - Token storage (Keychain)

struct SpotifyTokens: Codable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
}

enum Keychain {
    private static let service = "BetterShuffle"
    private static let account = "spotify-tokens"

    static func load() -> SpotifyTokens? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(SpotifyTokens.self, from: data)
    }

    static func save(_ tokens: SpotifyTokens) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        delete()
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            // Readable in the background after the phone's first unlock,
            // e.g. when the car automation runs with the phone locked.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(attrs as CFDictionary, nil)
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Client

/// Spotify Web API client using the February 2026 endpoint paths
/// (/playlists/{id}/items, POST /me/playlists). Auth is PKCE, no secret.
@MainActor
final class SpotifyClient {
    static let redirectURI = "bettershuffle-login://callback"
    static let callbackScheme = "bettershuffle-login"
    static let scopes = [
        "playlist-read-private", "playlist-read-collaborative",
        "playlist-modify-private", "playlist-modify-public",
        "user-library-read", "user-read-recently-played", "user-read-playback-state",
    ].joined(separator: " ")

    private let api = "https://api.spotify.com/v1"
    private let tokenURL = URL(string: "https://accounts.spotify.com/api/token")!
    private let session = URLSession(configuration: .ephemeral)

    var clientID: String
    private var tokens: SpotifyTokens?

    init(clientID: String) {
        self.clientID = clientID
        self.tokens = Keychain.load()
    }

    var isAuthorized: Bool { tokens != nil }

    func signOut() {
        tokens = nil
        Keychain.delete()
    }

    // MARK: Auth

    struct PendingAuth {
        let url: URL
        let verifier: String
        let state: String
    }

    func beginAuthorization() -> PendingAuth {
        let verifier = Self.randomURLSafe(bytes: 64)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomURLSafe(bytes: 16)
        var comps = URLComponents(string: "https://accounts.spotify.com/authorize")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "state", value: state),
        ]
        return PendingAuth(url: comps.url!, verifier: verifier, state: state)
    }

    func completeAuthorization(callback: URL, pending: PendingAuth) async throws {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let err = value("error") { throw SpotifyError(status: 0, message: "Authorisation refused: \(err)") }
        guard value("state") == pending.state else { throw SpotifyError(status: 0, message: "State mismatch, please try again.") }
        guard let code = value("code") else { throw SpotifyError(status: 0, message: "No code in callback.") }

        let json = try await postForm([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": clientID,
            "code_verifier": pending.verifier,
        ])
        guard let access = json["access_token"] as? String, let refresh = json["refresh_token"] as? String else {
            throw SpotifyError(status: 0, message: "Unexpected token response.")
        }
        let expires = (json["expires_in"] as? Double) ?? 3600
        let t = SpotifyTokens(accessToken: access, refreshToken: refresh, expiresAt: Date().addingTimeInterval(expires - 60))
        tokens = t
        Keychain.save(t)
    }

    private func refresh() async throws {
        guard var t = tokens else { throw SpotifyError(status: 401, message: "Not connected to Spotify.") }
        let json = try await postForm([
            "grant_type": "refresh_token",
            "refresh_token": t.refreshToken,
            "client_id": clientID,
        ])
        guard let access = json["access_token"] as? String else {
            throw SpotifyError(status: 401, message: "Couldn't refresh the Spotify login. Reconnect in Settings.")
        }
        t.accessToken = access
        if let newRefresh = json["refresh_token"] as? String { t.refreshToken = newRefresh } // PKCE refresh tokens rotate
        t.expiresAt = Date().addingTimeInterval(((json["expires_in"] as? Double) ?? 3600) - 60)
        tokens = t
        Keychain.save(t)
    }

    private func accessToken() async throws -> String {
        guard let t = tokens else { throw SpotifyError(status: 401, message: "Not connected to Spotify.") }
        if Date() >= t.expiresAt { try await refresh() }
        return tokens!.accessToken
    }

    private func postForm(_ fields: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = fields.map { "\(Self.formEncode($0.key))=\(Self.formEncode($0.value))" }
            .joined(separator: "&").data(using: .utf8)
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw SpotifyError(status: status, message: String(data: data, encoding: .utf8) ?? "")
        }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    // MARK: Requests

    @discardableResult
    func request(_ method: String, _ path: String, query: [String: String] = [:],
                 body: Any? = nil, retries: Int = 4) async throws -> Any? {
        var urlString = path.hasPrefix("http") ? path : api + path
        if !query.isEmpty {
            let q = query.map { "\(Self.formEncode($0.key))=\(Self.formEncode($0.value))" }.joined(separator: "&")
            urlString += (urlString.contains("?") ? "&" : "?") + q
        }
        guard let url = URL(string: urlString) else { throw SpotifyError(status: 0, message: "Bad URL \(urlString)") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, resp) = try await session.data(for: req)
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? 0

        if (200..<300).contains(status) {
            if data.isEmpty { return nil }
            return try? JSONSerialization.jsonObject(with: data)
        }
        if retries > 0 {
            if status == 401 {
                try await refresh()
                return try await request(method, path, query: query, body: body, retries: retries - 1)
            }
            if status == 429 {
                let wait = min(Double(http?.value(forHTTPHeaderField: "Retry-After") ?? "5") ?? 5, 30) + 1
                try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                return try await request(method, path, query: query, body: body, retries: retries - 1)
            }
            if status >= 500 {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                return try await request(method, path, query: query, body: body, retries: retries - 1)
            }
        }
        throw SpotifyError(status: status, message: Self.errorMessage(from: data))
    }

    private func paged(_ path: String, query: [String: String] = [:]) async throws -> [[String: Any]] {
        var out: [[String: Any]] = []
        var page = try await request("GET", path, query: query) as? [String: Any]
        while let p = page {
            out += (p["items"] as? [[String: Any]]) ?? []
            if let next = p["next"] as? String {
                page = try await request("GET", next) as? [String: Any]
            } else {
                page = nil
            }
        }
        return out
    }

    // MARK: Reads

    func meID() async throws -> String {
        let me = try await request("GET", "/me") as? [String: Any]
        return (me?["id"] as? String) ?? ""
    }

    func myPlaylists() async throws -> [PlaylistSummary] {
        try await paged("/me/playlists", query: ["limit": "50"]).compactMap { (p: [String: Any]) -> PlaylistSummary? in
            guard let id = p["id"] as? String, let uri = p["uri"] as? String else { return nil }
            let owner = (p["owner"] as? [String: Any])?["id"] as? String ?? ""
            return PlaylistSummary(id: id, name: (p["name"] as? String) ?? "Untitled", uri: uri,
                                   ownerID: owner, collaborative: (p["collaborative"] as? Bool) ?? false)
        }
    }

    /// False if the playlist is gone from your library (e.g. you deleted it).
    /// Spotify only removes a deleted playlist from the library, so asking for
    /// the playlist itself would still find it.
    func playlistExists(_ id: String) async throws -> Bool {
        if let answer = try? await request("GET", "/me/library/contains", query: ["uris": "spotify:playlist:\(id)"]),
           let saved = (answer as? [Bool])?.first {
            return saved
        }
        do {
            _ = try await request("GET", "/playlists/\(id)", query: ["fields": "id"])
            return true
        } catch let e as SpotifyError where e.status == 404 {
            return false
        }
    }

    func playlistTracks(_ id: String) async throws -> [Track] {
        try await paged("/playlists/\(id)/items", query: ["limit": "50"]).compactMap { (entry: [String: Any]) -> Track? in
            // Field renamed from "track" to "item" in 2026; accept either.
            let obj = (entry["item"] as? [String: Any]) ?? (entry["track"] as? [String: Any])
            return Self.track(from: obj, addedAt: entry["added_at"] as? String)
        }
    }

    func likedTracks() async throws -> [Track] {
        try await paged("/me/tracks", query: ["limit": "50"]).compactMap { (entry: [String: Any]) -> Track? in
            let obj = (entry["track"] as? [String: Any]) ?? (entry["item"] as? [String: Any])
            return Self.track(from: obj, addedAt: entry["added_at"] as? String)
        }
    }

    /// Last 50 plays. In practice only songs played to the end show up here.
    func recentlyPlayed() async throws -> [PlayEvent] {
        let res = try await request("GET", "/me/player/recently-played", query: ["limit": "50"]) as? [String: Any]
        let items = (res?["items"] as? [[String: Any]]) ?? []
        return items.compactMap { (it: [String: Any]) -> PlayEvent? in
            let obj = (it["track"] as? [String: Any]) ?? (it["item"] as? [String: Any])
            guard let t = Self.track(from: obj, addedAt: nil),
                  let when = Self.parseDate(it["played_at"] as? String) else { return nil }
            let ctx = (it["context"] as? [String: Any])?["uri"] as? String
            return PlayEvent(track: t, playedAt: when, contextURI: ctx)
        }
    }

    func playbackState() async -> PlaybackInfo? {
        guard let pb = (try? await request("GET", "/me/player")) as? [String: Any] else { return nil }
        return PlaybackInfo(
            isPlaying: (pb["is_playing"] as? Bool) ?? false,
            contextURI: (pb["context"] as? [String: Any])?["uri"] as? String,
            track: Self.track(from: pb["item"] as? [String: Any], addedAt: nil)
        )
    }

    // MARK: Writes

    func createPlaylist(name: String, description: String) async throws -> (id: String, uri: String) {
        let res = try await request("POST", "/me/playlists", body: [
            "name": name, "public": false, "description": description,
        ]) as? [String: Any]
        guard let id = res?["id"] as? String, let uri = res?["uri"] as? String else {
            throw SpotifyError(status: 0, message: "Couldn't create the playlist.")
        }
        return (id, uri)
    }

    func setDescription(_ id: String, _ description: String) async {
        _ = try? await request("PUT", "/playlists/\(id)", body: ["description": description])
    }

    /// Deletes a playlist the way the Spotify app does: by removing it from the library.
    func deletePlaylist(uri: String) async throws {
        do {
            try await request("DELETE", "/me/library", query: ["uris": uri])
        } catch let e as SpotifyError where e.status == 404 {
            // Already gone.
        }
    }

    func replaceTracks(_ id: String, uris: [String]) async throws {
        let first = Array(uris.prefix(100))
        try await request("PUT", "/playlists/\(id)/items", body: ["uris": first])
        var i = 100
        while i < uris.count {
            let chunk = Array(uris[i..<min(i + 100, uris.count)])
            try await request("POST", "/playlists/\(id)/items", body: ["uris": chunk])
            i += 100
        }
    }

    // MARK: Helpers

    static func track(from obj: [String: Any]?, addedAt: String?) -> Track? {
        guard let obj, let uri = obj["uri"] as? String else { return nil }
        if let type = obj["type"] as? String, type != "track" { return nil }
        if (obj["is_local"] as? Bool) == true { return nil }
        let artists = (obj["artists"] as? [[String: Any]]) ?? []
        let album = (obj["album"] as? [String: Any]) ?? [:]
        return Track(
            uri: uri,
            name: (obj["name"] as? String) ?? "?",
            artistIDs: artists.map { ($0["id"] as? String) ?? ($0["name"] as? String) ?? "?" },
            artistNames: artists.map { ($0["name"] as? String) ?? "?" },
            albumID: (album["id"] as? String) ?? (album["name"] as? String) ?? uri,
            addedAt: parseDate(addedAt)
        )
    }

    static func parseDate(_ s: String?) -> Date? {
        guard let s else { return nil }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: s) { return d }
        return ISO8601DateFormatter().date(from: s)
    }

    private static func errorMessage(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String { return msg }
            if let msg = obj["error_description"] as? String { return msg }
        }
        return String(data: data, encoding: .utf8) ?? "Unknown error"
    }

    static func formEncode(_ s: String) -> String {
        // ASCII-only unreserved set (CharacterSet.alphanumerics would let
        // non-ASCII letters through unencoded).
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomURLSafe(bytes count: Int) -> String {
        var g = SystemRandomNumberGenerator()
        let bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &g) }
        return base64URL(Data(bytes))
    }
}

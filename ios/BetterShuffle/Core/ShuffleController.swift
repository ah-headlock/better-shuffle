import CryptoKit
import Foundation
import Observation

/// Owns the app's state and does the work: sync listening history, detect
/// skips, and rebuild the shuffled playlists. Shared by the UI, the Shortcuts
/// action and background refresh (all run in the app's process).
@MainActor
@Observable
final class ShuffleController {
    static let shared = ShuffleController()

    private(set) var data: AppData
    private(set) var isBusy = false
    private(set) var authorized = false
    var lastError: String?

    @ObservationIgnored private var client: SpotifyClient

    private init() {
        let loaded = (try? Data(contentsOf: Self.fileURL)).flatMap { try? JSONDecoder().decode(AppData.self, from: $0) }
        let d = loaded ?? AppData()
        data = d
        client = SpotifyClient(clientID: d.clientID)
        authorized = client.isAuthorized
    }

    // MARK: Persistence

    private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("bettershuffle.json")
    }

    private func save() {
        guard let encoded = try? JSONEncoder().encode(data) else { return }
        // Readable after first unlock so background runs work with the phone locked.
        try? encoded.write(to: Self.fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    // MARK: Setup

    var isConfigured: Bool { !data.clientID.isEmpty }

    func setClientID(_ id: String) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != data.clientID {
            client.signOut()
            data.clientID = trimmed
            client = SpotifyClient(clientID: trimmed)
            authorized = false
            save()
        }
    }

    func beginAuthorization() -> SpotifyClient.PendingAuth {
        client.beginAuthorization()
    }

    func completeAuthorization(callback: URL, pending: SpotifyClient.PendingAuth) async {
        do {
            try await client.completeAuthorization(callback: callback, pending: pending)
            authorized = true
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func signOut() {
        client.signOut()
        authorized = false
    }

    // MARK: Sources & settings

    func addSource(_ src: SourceConfig) {
        guard !data.sources.contains(where: { $0.key == src.key }) else { return }
        data.sources.append(src)
        save()
    }

    /// Stops shuffling a playlist, optionally deleting its shuffled copy. Returns
    /// an error message, in which case nothing was changed.
    func stopShuffling(_ key: String, deleteCopy: Bool) async -> String? {
        guard !isBusy else { return "It's reshuffling right now. Try again in a moment." }
        isBusy = true
        defer { isBusy = false }
        let original = data.sources.first { $0.key == key }?.sourceContextURI
        if deleteCopy, let copy = data.state[key]?.targetURI, copy != original {
            do {
                try await client.deletePlaylist(uri: copy)
            } catch {
                return error.localizedDescription
            }
        }
        removeSource(key)
        return nil
    }

    private func removeSource(_ key: String) {
        data.sources.removeAll { $0.key == key }
        data.state[key] = nil
        save()
    }

    func renameTarget(_ key: String, to name: String) {
        guard let i = data.sources.firstIndex(where: { $0.key == key }) else { return }
        data.sources[i].targetName = name
        save()
    }

    func updateSettings(_ s: ShuffleSettings) {
        data.settings = s
        save()
    }

    func resetCycle(_ key: String) {
        var st = data.state[key] ?? SourceState()
        st.cycle += 1
        st.consumed = [:]
        data.state[key] = st
        save()
    }

    func myPlaylists() async throws -> (playlists: [PlaylistSummary], meID: String) {
        let me = try await client.meID()
        return (try await client.myPlaylists(), me)
    }

    /// Songs you skip most, for the detail screen.
    func mostSkipped(in key: String, limit: Int = 10) -> [(name: String, skips: Int, plays: Int)] {
        let st = data.state[key]
        let names = st?.trackNames ?? [:]
        let uris = Set(st?.builds.last?.uris ?? [])
        return data.stats
            .filter { uris.contains($0.key) && $0.value.skips > 0 }
            .sorted { $0.value.skips - $0.value.plays / 2 > $1.value.skips - $1.value.plays / 2 }
            .prefix(limit)
            .map { (name: names[$0.key] ?? $0.key, skips: $0.value.skips, plays: $0.value.plays) }
    }

    // MARK: Run

    /// Sync then rebuild. Returns a short human-readable summary.
    @discardableResult
    func run(force: Bool, trigger: String) async -> String {
        guard !isBusy else { return "Already running." }
        guard authorized else { return "Not connected to Spotify yet. Open Better Shuffle to set it up." }
        guard !data.sources.isEmpty else { return "No playlists chosen yet. Open Better Shuffle to add one." }
        isBusy = true
        defer { isBusy = false }

        var log: [String] = []
        do {
            let pools = try await fetchPools(log: &log)
            let playback = await client.playbackState()
            try await sync(pools: pools, playback: playback, log: &log)
            try await rebuild(pools: pools, playback: playback, force: force, log: &log)
            lastError = nil
        } catch {
            log.append("Error: \(error.localizedDescription)")
            lastError = error.localizedDescription
        }
        data.lastRun = Date()
        data.lastRunLog = ["\(trigger) at \(Date().formatted(date: .omitted, time: .shortened))"] + log
        save()
        return log.joined(separator: "\n")
    }

    // MARK: Sync

    private func sync(pools: [String: [Track]], playback: PlaybackInfo?, log: inout [String]) async throws {
        let events = try await client.recentlyPlayed()
        let matchers = pools.mapValues { TrackMatcher($0) }
        let ordered = data.sources.compactMap { matchers[$0.key] }
        let cutoff = Date().addingTimeInterval(-AppData.retentionDays * 86_400)
        var known = Set(data.plays.map { $0.dedupeKey })
        var newPlays: [PlayRecord] = []

        // Plays older than the retention window are ignored so lifetime stats
        // are never double-counted after old raw plays are pruned.
        for e in events where e.playedAt > cutoff {
            let rec = PlayRecord(uri: e.track.uri, playedAt: e.playedAt, contextURI: e.contextURI,
                                 name: e.track.name, artistIDs: e.track.artistIDs,
                                 artistNames: e.track.artistNames, albumID: e.track.albumID)
            guard !known.contains(rec.dedupeKey) else { continue }
            known.insert(rec.dedupeKey)
            data.plays.append(rec)
            newPlays.append(rec)
            let uri = Self.statsURI(for: rec, matchers: ordered)
            var agg = data.stats[uri] ?? AggregateStats()
            agg.plays += 1
            if agg.lastPlayed.map({ rec.playedAt > $0 }) ?? true { agg.lastPlayed = rec.playedAt }
            data.stats[uri] = agg
        }
        data.plays.sort { $0.playedAt < $1.playedAt }
        data.plays.removeAll { $0.playedAt < cutoff }
        data.skipKeys = data.skipKeys.filter { $0.value > cutoff }

        log.append("Recorded \(newPlays.count) new play\(newPlays.count == 1 ? "" : "s").")

        let now = Date()
        let since = min(newPlays.map(\.playedAt).min() ?? now, now).addingTimeInterval(-86_400)
        let playedTracks = Dictionary(data.plays.map { ($0.uri, $0.asTrack) }, uniquingKeysWith: { a, _ in a })

        for src in data.sources {
            guard let matcher = matchers[src.key] else { continue }
            var st = data.state[src.key] ?? SourceState()
            let target = st.targetURI

            // Plays saved under another version's ID: move them to the playlist's own.
            for (uri, entry) in st.consumed where !matcher.contains(uri) {
                guard let track = playedTracks[uri], let own = matcher.match(track)?.uri else { continue }
                st.consumed[uri] = nil
                if st.consumed[own] == nil { st.consumed[own] = entry }
            }

            // Anything heard from the shuffled copy or the original counts toward this cycle.
            for p in newPlays {
                guard let ctx = p.contextURI, ctx == target || src.matchesSourceContext(ctx) else { continue }
                let uri = matcher.match(p.asTrack)?.uri ?? p.uri
                if st.consumed[uri] == nil {
                    st.consumed[uri] = ConsumedEntry(how: "played", at: p.playedAt)
                }
            }

            var skipped = 0
            if let target {
                let heard = data.plays
                    .filter { $0.contextURI == target && $0.playedAt >= since }
                    .map { SkipDetector.Heard(uri: Self.certainURI($0.asTrack, matcher), at: $0.playedAt) }
                var stoppedOn: String?
                if let playback, playback.contextURI == target, let track = playback.track {
                    stoppedOn = Self.certainURI(track, matcher)
                }
                let found = SkipDetector.skips(heard: heard, stoppedOn: stoppedOn, now: now,
                                               builds: st.builds, maxJump: data.settings.skipDetectionMaxJump)
                for skip in found {
                    let key = "\(skip.uri)|\(src.key)|\(Int(skip.after.timeIntervalSince1970))"
                    guard data.skipKeys[key] == nil else { continue }
                    data.skipKeys[key] = skip.at
                    data.stats[skip.uri, default: AggregateStats()].skips += 1
                    if st.consumed[skip.uri] == nil {
                        st.consumed[skip.uri] = ConsumedEntry(how: "skipped", at: skip.at)
                    }
                    skipped += 1
                }
            }
            data.state[src.key] = st
            if skipped > 0 { log.append("\(src.name): \(skipped) skip\(skipped == 1 ? "" : "s") detected.") }
        }
    }

    private static func certainURI(_ track: Track, _ matcher: TrackMatcher) -> String? {
        guard let m = matcher.match(track), m.certain else { return nil }
        return m.uri
    }

    /// Lifetime stats are kept under the playlist's version of a song.
    private static func statsURI(for rec: PlayRecord, matchers: [TrackMatcher]) -> String {
        if matchers.contains(where: { $0.contains(rec.uri) }) { return rec.uri }
        return matchers.lazy.compactMap { $0.match(rec.asTrack)?.uri }.first ?? rec.uri
    }

    // MARK: Rebuild

    /// Songs in each source, by source key. A source that can't be read is
    /// logged and left out, so it doesn't stop the others.
    private func fetchPools(log: inout [String]) async throws -> [String: [Track]] {
        var pools: [String: [Track]] = [:]
        for src in data.sources {
            do {
                pools[src.key] = try await fetchPool(src)
            } catch let e as SpotifyError where e.status == 403 || e.status == 404 {
                log.append(e.message)
            }
        }
        return pools
    }

    private func fetchPool(_ src: SourceConfig) async throws -> [Track] {
        let tracks: [Track]
        if let pid = src.playlistID {
            do {
                tracks = try await client.playlistTracks(pid)
            } catch let e as SpotifyError where e.status == 403 || e.status == 404 {
                throw SpotifyError(status: e.status, message:
                    "Can't read the songs in \(src.name). Spotify only lets apps read playlists you own or "
                    + "collaborate on. Copy its songs into a playlist of your own and add that instead.")
            }
        } else {
            tracks = try await client.likedTracks()
        }
        var seen = Set<String>()
        return tracks.filter { seen.insert($0.uri).inserted }
    }

    private func poolSignature(_ pool: [Track], consumed: [String: ConsumedEntry]) -> String {
        // Changes when songs are added/removed or you hear/skip something new.
        // Uses a count rather than timestamps because plays made offline in the
        // car can arrive hours later stamped with the original time.
        let joined = pool.map(\.uri).sorted().joined(separator: "\n")
        let hex = SHA256.hash(data: Data(joined.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let heard = pool.filter { consumed[$0.uri] != nil }.count
        return "\(hex):\(heard)"
    }

    private func rebuild(pools: [String: [Track]], playback: PlaybackInfo?, force: Bool,
                         log: inout [String]) async throws {
        let now = Date()
        let s = data.settings
        var rng = SystemRandomNumberGenerator()

        for src in data.sources {
            guard let pool = pools[src.key] else { continue }
            guard !pool.isEmpty else {
                log.append("\(src.name): no playable songs, skipped.")
                continue
            }
            let matcher = TrackMatcher(pool)
            var st = data.state[src.key] ?? SourceState()

            // Recreate the shuffled copy if you deleted it.
            if let tid = st.targetID {
                let exists = try await client.playlistExists(tid)
                if !exists {
                    st.targetID = nil
                    st.targetURI = nil
                }
            }
            data.state[src.key] = st

            let pbHere: PlaybackInfo? = (playback?.contextURI != nil && playback?.contextURI == st.targetURI) ? playback : nil
            let lastPlay: PlayRecord? = st.targetURI.flatMap { t in data.plays.last(where: { $0.contextURI == t }) }

            if !force {
                if pbHere?.isPlaying == true {
                    log.append("\(src.name): you're listening to it right now, left it alone.")
                    continue
                }
                if let lp = lastPlay, now.timeIntervalSince(lp.playedAt) < Double(s.quietMinutes) * 60 {
                    log.append("\(src.name): played in the last \(s.quietMinutes) min, waiting until you've stopped.")
                    continue
                }
                if let lb = st.builds.last, st.targetID != nil {
                    let changed = lb.poolSig != poolSignature(pool, consumed: st.consumed)
                        || now.timeIntervalSince(lb.builtAt) > Double(s.rebuildEveryHours) * 3600
                    if !changed {
                        log.append("\(src.name): nothing new since the last shuffle.")
                        continue
                    }
                }
            }

            var stats: [String: TrackStats] = [:]
            for t in pool {
                let a = data.stats[t.uri]
                stats[t.uri] = TrackStats(lastPlayed: a?.lastPlayed, plays: a?.plays ?? 0, skips: a?.skips ?? 0)
            }
            var buriedSet = Set<String>()
            if s.buryAfterNetSkips > 0 {
                for t in pool where (stats[t.uri]?.netSkips ?? 0) >= Double(s.buryAfterNetSkips) {
                    buriedSet.insert(t.uri)
                }
            }

            var unplayed = pool.filter { st.consumed[$0.uri] == nil && !buriedSet.contains($0.uri) }
            if unplayed.isEmpty {
                // Songs heard after the last unheard one (the playlist keeps
                // going into the already-heard section) belong to the new cycle.
                var carried: [PlayRecord] = []
                if let finishedAt = st.consumed.values.map(\.at).max(), let target = st.targetURI {
                    carried = data.plays.filter {
                        $0.playedAt > finishedAt && ($0.contextURI == target || src.matchesSourceContext($0.contextURI))
                    }
                }
                st.cycle += 1
                st.consumed = [:]
                for p in carried {
                    let uri = matcher.match(p.asTrack)?.uri ?? p.uri
                    if st.consumed[uri] == nil {
                        st.consumed[uri] = ConsumedEntry(how: "played", at: p.playedAt)
                    }
                }
                unplayed = pool.filter { st.consumed[$0.uri] == nil && !buriedSet.contains($0.uri) }
                log.append("\(src.name): you've heard everything, starting round \(st.cycle).")
            }
            let played = pool.filter { st.consumed[$0.uri] != nil && !buriedSet.contains($0.uri) }
            let buried = pool.filter { buriedSet.contains($0.uri) }
            let seed = data.plays.suffix(5).map(\.asTrack)

            var order = ShuffleEngine.buildOrder(
                unplayed: unplayed, played: played, buried: buried, stats: stats,
                now: now, settings: s, rng: &rng, seedRecent: seed)

            // Resume anchor: when the car reconnects, Spotify resumes the song
            // you were on. Keeping it at #1 means it flows straight into
            // unheard songs instead of landing in the already-heard section.
            if s.resumeAnchor {
                var anchor = pbHere?.track.flatMap { matcher.match($0)?.uri }
                if anchor == nil, let lp = lastPlay, now.timeIntervalSince(lp.playedAt) < 12 * 3600 {
                    anchor = matcher.match(lp.asTrack)?.uri
                }
                if let a = anchor, let idx = order.firstIndex(where: { $0.uri == a }) {
                    let anchored = order.remove(at: idx)
                    order.insert(anchored, at: 0)
                }
            }
            if s.maxTracks > 0, order.count > s.maxTracks {
                order = Array(order.prefix(s.maxTracks))
            }
            let uris = order.map(\.uri)
            let eligible = pool.count - buried.count
            let desc = "Better Shuffle of \(src.name). Round \(st.cycle): \(unplayed.count) of \(eligible) still to hear. "
                + "Play with shuffle off. Updated \(now.formatted(date: .abbreviated, time: .shortened))."

            if st.targetID == nil {
                let pl = try await client.createPlaylist(name: src.targetName, description: desc)
                st.targetID = pl.id
                st.targetURI = pl.uri
                log.append("Created \"\(src.targetName)\".")
            }
            try await client.replaceTracks(st.targetID!, uris: uris)
            await client.setDescription(st.targetID!, desc)

            st.builds.append(BuildRecord(builtAt: now, uris: uris, poolSig: poolSignature(pool, consumed: st.consumed)))
            if st.builds.count > 10 { st.builds.removeFirst(st.builds.count - 10) }
            st.poolSize = eligible
            st.trackNames = Dictionary(pool.map { ($0.uri, $0.label) }, uniquingKeysWith: { a, _ in a })
            st.buriedCount = buried.count
            st.lastSummary = "\(unplayed.count) of \(eligible) still to hear"
            data.state[src.key] = st
            save()
            log.append("\(src.name): reshuffled. \(unplayed.count) unheard songs first"
                       + (buried.isEmpty ? "." : ", \(buried.count) buried at the end."))
        }
    }
}

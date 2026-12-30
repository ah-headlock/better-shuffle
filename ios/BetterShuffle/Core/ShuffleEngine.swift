import Foundation

/// Pure shuffle logic: weighting and spacing. No Spotify or storage code here.
enum ShuffleEngine {

    static func weight(for track: Track, stats: TrackStats, now: Date, cfg: WeightConfig) -> Double {
        var w = 1.0

        // Staleness: how long since you last heard it. Never heard (as far as
        // our history goes) counts as fully stale.
        let days: Double
        if let last = stats.lastPlayed {
            days = max(0, now.timeIntervalSince(last) / 86_400)
        } else {
            days = cfg.stalenessDays
        }
        w *= 1 + cfg.stalenessBoost * min(days, cfg.stalenessDays) / max(cfg.stalenessDays, 1)

        // Recently added to the source.
        if let added = track.addedAt, now.timeIntervalSince(added) / 86_400 <= cfg.freshDays {
            w *= cfg.freshBoost
        }

        // Skips.
        w /= 1 + cfg.skipPenalty * stats.netSkips
        return max(w, 1e-6)
    }

    /// Weighted random permutation (Efraimidis–Spirakis). Heavier songs tend
    /// to land earlier, but every order is still possible.
    static func weightedOrder<G: RandomNumberGenerator>(_ tracks: [Track], weights: [String: Double], rng: inout G) -> [Track] {
        var keyed: [(key: Double, track: Track)] = []
        keyed.reserveCapacity(tracks.count)
        for t in tracks {
            var u = Double.random(in: 0..<1, using: &rng)
            if u <= 0 { u = 1e-12 }
            keyed.append((key: log(u) / (weights[t.uri] ?? 1), track: t))
        }
        keyed.sort { $0.key > $1.key }
        return keyed.map { $0.track }
    }

    /// Per-artist (or per-album) gap. Something that makes up a big share of
    /// the list gets a smaller gap so the rule stays achievable; everything
    /// else gets the full gap. `slack` leaves room so a big artist isn't forced
    /// into a rigid every-Nth-song pattern.
    static func gaps(_ tracks: [Track], wanted: Int, slack: Double = 0.85, key: (Track) -> String) -> [String: Int] {
        let n = tracks.count
        var counts: [String: Int] = [:]
        for t in tracks { counts[key(t), default: 0] += 1 }
        var out: [String: Int] = [:]
        for (k, c) in counts {
            if c <= 1 || wanted <= 0 {
                out[k] = wanted
            } else {
                let fit = Int((Double(n) * slack - 1) / Double(c - 1)) - 1
                out[k] = max(0, min(wanted, fit))
            }
        }
        return out
    }

    /// Re-sequence a (weighted) order so the same artist doesn't come up again
    /// within `artistGap` songs and the same album within `albumGap` songs,
    /// staying as close to the input order as the rules allow.
    /// `seedRecent`: songs heard just before this list starts.
    static func spaceOut(_ ordered: [Track], artistGap: Int, albumGap: Int,
                         seedRecent: [Track] = [], lookahead: Int = 250) -> [Track] {
        let aGaps = gaps(ordered, wanted: artistGap) { $0.primaryArtist }
        let bGaps = gaps(ordered, wanted: albumGap) { $0.albumID }

        var remaining = ordered
        var result: [Track] = []
        result.reserveCapacity(ordered.count)

        var leftByArtist: [String: Int] = [:]
        for t in remaining { leftByArtist[t.primaryArtist, default: 0] += 1 }

        // Position each artist/album was last heard at. Seed songs sit at
        // negative positions, i.e. just before the list starts.
        var lastArtist: [String: Int] = [:]
        var lastAlbum: [String: Int] = [:]
        for (i, t) in seedRecent.enumerated() {
            let pos = i - seedRecent.count
            for a in t.artistIDs { lastArtist[a] = pos }
            lastAlbum[t.albumID] = pos
        }

        func songsSinceArtist(_ a: String) -> Int {
            guard let p = lastArtist[a] else { return Int.max }
            return result.count - p - 1
        }
        func songsSinceAlbum(_ b: String) -> Int {
            guard let p = lastAlbum[b] else { return Int.max }
            return result.count - p - 1
        }
        func artistOK(_ t: Track) -> Bool {
            t.artistIDs.allSatisfy { songsSinceArtist($0) >= (aGaps[$0] ?? artistGap) }
        }
        func albumOK(_ t: Track) -> Bool {
            songsSinceAlbum(t.albumID) >= (bGaps[t.albumID] ?? albumGap)
        }
        func lastSeen(_ t: Track) -> Int {
            t.artistIDs.map { songsSinceArtist($0) }.min() ?? Int.max
        }

        while !remaining.isEmpty {
            let window = min(lookahead, remaining.count)
            var pick: Int?

            // Urgency: if an artist has so many songs left that they only fit
            // with their gap if one goes now, place one now. Stops a dominant
            // artist piling up at the end.
            if artistGap > 0 {
                let nLeft = remaining.count
                var urgent = Set<String>()
                for (artist, count) in leftByArtist where count > 0 {
                    let gap = aGaps[artist] ?? artistGap
                    if (count - 1) * (gap + 1) + 1 >= nLeft { urgent.insert(artist) }
                }
                if !urgent.isEmpty {
                    pick = remaining.firstIndex { urgent.contains($0.primaryArtist) && artistOK($0) && albumOK($0) }
                }
            }
            if pick == nil {
                pick = (0..<window).first { artistOK(remaining[$0]) && albumOK(remaining[$0]) }
            }
            if pick == nil {
                pick = (0..<window).first { artistOK(remaining[$0]) }
            }
            if pick == nil {
                // Nothing satisfies the rules: take whichever artist we've gone
                // longest without hearing.
                pick = (0..<window).max { lastSeen(remaining[$0]) < lastSeen(remaining[$1]) }
            }

            let t = remaining.remove(at: pick ?? 0)
            leftByArtist[t.primaryArtist, default: 0] -= 1
            let pos = result.count
            for a in t.artistIDs { lastArtist[a] = pos }
            lastAlbum[t.albumID] = pos
            result.append(t)
        }
        return result
    }

    /// Full playlist order: songs not heard this cycle first, then the ones
    /// already heard (so the playlist never runs dry), then songs you keep
    /// skipping at the very end.
    static func buildOrder<G: RandomNumberGenerator>(
        unplayed: [Track], played: [Track], buried: [Track],
        stats: [String: TrackStats], now: Date, settings: ShuffleSettings,
        rng: inout G, seedRecent: [Track] = []
    ) -> [Track] {
        var weights: [String: Double] = [:]
        for t in unplayed + played + buried {
            weights[t.uri] = weight(for: t, stats: stats[t.uri] ?? TrackStats(), now: now, cfg: settings.weights)
        }
        let keep = max(settings.artistGap, settings.albumGap, 1)
        var out: [Track] = []
        for section in [unplayed, played, buried] where !section.isEmpty {
            let seed = Array((seedRecent + out).suffix(keep))
            let weighted = weightedOrder(section, weights: weights, rng: &rng)
            out += spaceOut(weighted, artistGap: settings.artistGap, albumGap: settings.albumGap, seedRecent: seed)
        }
        return out
    }
}

/// Matches a song from Spotify's history to the playlist's version of it.
/// Spotify can log a different ID for the same recording than the one in the
/// playlist, so fall back to title + main artist when the ID isn't there.
struct TrackMatcher {
    private var uris = Set<String>()
    private var byKey: [String: [String]] = [:]

    init(_ pool: [Track]) {
        for t in pool {
            guard uris.insert(t.uri).inserted else { continue }
            byKey[Self.key(t), default: []].append(t.uri)
        }
    }

    func contains(_ uri: String) -> Bool { uris.contains(uri) }

    /// `certain` is false when several songs in the playlist share the title and artist.
    func match(_ t: Track) -> (uri: String, certain: Bool)? {
        if uris.contains(t.uri) { return (t.uri, true) }
        guard let found = byKey[Self.key(t)], let first = found.first else { return nil }
        return (first, found.count == 1)
    }

    private static func key(_ t: Track) -> String {
        let raw = "\(t.name)|\(t.artistNames.first ?? "")"
        return raw.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

/// Works out skips from gaps in the listening history. Spotify only logs songs
/// that finish, so going from #7 to #10 of the list means #8 and #9 were skipped.
enum SkipDetector {
    /// `uri` is the playlist's version of the song, or nil if it couldn't be placed.
    struct Heard {
        let uri: String?
        let at: Date
    }

    struct Skip: Equatable {
        let uri: String
        /// When the song before the gap finished. Identifies the gap, so the same
        /// skip isn't counted again once the song after it finishes too.
        let after: Date
        let at: Date
    }

    /// `heard` is in time order. `stoppedOn` is the song currently loaded in the
    /// player, which catches skips made just before stopping.
    static func skips(heard: [Heard], stoppedOn: String?, now: Date,
                      builds: [BuildRecord], maxJump: Int) -> [Skip] {
        var steps = heard
        if let stoppedOn { steps.append(Heard(uri: stoppedOn, at: now)) }
        var out: [Skip] = []
        for (a, b) in zip(steps, steps.dropFirst()) {
            guard let ua = a.uri, let ub = b.uri,
                  b.at.timeIntervalSince(a.at) <= 45 * 60,
                  let ba = build(at: a.at, in: builds),
                  let bb = build(at: b.at, in: builds),
                  ba.builtAt == bb.builtAt,
                  let pa = ba.uris.firstIndex(of: ua),
                  let pb = ba.uris.firstIndex(of: ub) else { continue }
            let between = pb - pa - 1
            // A bigger jump is treated as picking a song.
            guard between >= 1, between <= maxJump else { continue }
            for uri in ba.uris[(pa + 1)..<pb] {
                out.append(Skip(uri: uri, after: a.at, at: b.at))
            }
        }
        return out
    }

    private static func build(at date: Date, in builds: [BuildRecord]) -> BuildRecord? {
        builds.last { $0.builtAt <= date }
    }
}

/// Small seedable generator for tests and reproducible previews.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

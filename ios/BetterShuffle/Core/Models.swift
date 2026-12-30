import Foundation

struct Track: Codable, Hashable, Identifiable {
    let uri: String
    let name: String
    let artistIDs: [String]
    let artistNames: [String]
    let albumID: String
    var addedAt: Date?

    var id: String { uri }
    var primaryArtist: String { artistIDs.first ?? "unknown:\(uri)" }
    var label: String { "\(artistNames.joined(separator: ", ")) – \(name)" }
}

struct TrackStats {
    var lastPlayed: Date?
    var plays: Int = 0
    var skips: Int = 0

    /// A full listen cancels out half a skip, so a song you skipped once but
    /// have played through plenty of times isn't punished forever.
    var netSkips: Double { max(0, Double(skips) - 0.5 * Double(plays)) }
}

struct WeightConfig: Codable, Equatable {
    /// Up to (1 + boost)x more likely for songs not heard in `stalenessDays`.
    var stalenessBoost: Double = 1.0
    var stalenessDays: Double = 180
    /// Multiplier for songs added to the source in the last `freshDays`.
    var freshBoost: Double = 3.0
    var freshDays: Double = 30
    /// How hard each net skip pushes a song back.
    var skipPenalty: Double = 0.7
}

struct ShuffleSettings: Codable, Equatable {
    var artistGap: Int = 4
    var albumGap: Int = 2
    var maxTracks: Int = 500
    /// Net skips before a song is buried at the end. 0 turns burying off.
    var buryAfterNetSkips: Int = 3
    /// A jump bigger than this counts as you picking a song, not skipping.
    var skipDetectionMaxJump: Int = 5
    /// Don't rebuild within this long of your last play from the playlist (unless forced).
    var quietMinutes: Int = 20
    /// Keep the song you stopped on at #1 so a car resume flows into unheard songs.
    var resumeAnchor: Bool = true
    /// Reshuffle at least this often even if nothing changed.
    var rebuildEveryHours: Int = 24
    var weights = WeightConfig()
}

/// A playlist the user wants a shuffled copy of.
struct SourceConfig: Codable, Hashable, Identifiable {
    /// "liked" or "playlist:<id>"
    var key: String
    var name: String
    /// nil means Liked Songs.
    var playlistID: String?
    var targetName: String

    var id: String { key }
    var isLiked: Bool { playlistID == nil }

    static func liked() -> SourceConfig {
        SourceConfig(key: "liked", name: "Liked Songs", playlistID: nil, targetName: "Liked Songs (Better Shuffle)")
    }

    static func playlist(id: String, name: String) -> SourceConfig {
        SourceConfig(key: "playlist:\(id)", name: name, playlistID: id, targetName: "\(name) (Better Shuffle)")
    }

    var sourceContextURI: String? { playlistID.map { "spotify:playlist:\($0)" } }

    func matchesSourceContext(_ ctx: String?) -> Bool {
        guard let ctx else { return false }
        if isLiked { return ctx.hasSuffix(":collection") }
        return ctx == sourceContextURI
    }
}

// MARK: - Persisted state

struct PlayRecord: Codable, Hashable {
    let uri: String
    let playedAt: Date
    let contextURI: String?
    let name: String
    let artistIDs: [String]
    let artistNames: [String]
    let albumID: String

    var dedupeKey: String { "\(uri)|\(Int(playedAt.timeIntervalSince1970 * 1000))" }

    var asTrack: Track {
        Track(uri: uri, name: name, artistIDs: artistIDs, artistNames: artistNames, albumID: albumID, addedAt: nil)
    }
}

struct AggregateStats: Codable {
    var lastPlayed: Date?
    var plays: Int = 0
    var skips: Int = 0
}

struct ConsumedEntry: Codable {
    var how: String   // "played" or "skipped"
    var at: Date
}

struct BuildRecord: Codable {
    var builtAt: Date
    var uris: [String]
    var poolSig: String
}

struct SourceState: Codable {
    var targetID: String?
    var targetURI: String?
    var cycle: Int = 1
    var consumed: [String: ConsumedEntry] = [:]
    var builds: [BuildRecord] = []
    var lastSummary: String?
    var poolSize: Int?
    var buriedCount: Int?
    /// Song labels by URI. Optional so state saved by older versions still loads.
    var trackNames: [String: String]?
}

struct AppData: Codable {
    var clientID: String = ""
    var settings = ShuffleSettings()
    var sources: [SourceConfig] = []
    var state: [String: SourceState] = [:]

    /// Raw plays, kept for `retentionDays` (used for skip detection and cycle carry-over).
    var plays: [PlayRecord] = []
    /// Lifetime per-track stats, so old raw plays can be pruned.
    var stats: [String: AggregateStats] = [:]
    /// Dedupe keys for skips already counted.
    var skipKeys: [String: Date] = [:]

    var lastRun: Date?
    var lastRunLog: [String] = []

    static let retentionDays: Double = 45
}

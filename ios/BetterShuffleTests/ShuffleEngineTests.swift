import XCTest
@testable import BetterShuffle

/// Mirrors the Python simulation's engine checks. Run with Cmd+U.
final class ShuffleEngineTests: XCTestCase {

    /// 200 songs: one artist with 40 (20% of the library) across 4 albums,
    /// 32 artists with 5 songs each across 2 albums.
    private func library() -> [Track] {
        var out: [Track] = []
        let old = Date(timeIntervalSince1970: 1_704_067_200) // 2024-01-01
        for i in 0..<40 {
            out.append(Track(uri: "spotify:track:big\(i)", name: "Big \(i)", artistIDs: ["big"],
                             artistNames: ["Big Artist"], albumID: "bigalb\(i % 4)", addedAt: old))
        }
        for a in 0..<32 {
            for i in 0..<5 {
                out.append(Track(uri: "spotify:track:a\(a)t\(i)", name: "Song \(a)-\(i)", artistIDs: ["art\(a)"],
                                 artistNames: ["Artist \(a)"], albumID: "alb\(a)-\(i % 2)", addedAt: old))
            }
        }
        return out
    }

    func testSpacingKeepsArtistsAndAlbumsApart() {
        let lib = library()
        var rng = SplitMix64(seed: 1)
        var worstArtistGap = Int.max
        var albumBackToBack = 0
        var maxTailShare = 0.0

        for _ in 0..<50 {
            let shuffled = lib.shuffled(using: &rng)
            let out = ShuffleEngine.spaceOut(shuffled, artistGap: 4, albumGap: 2)
            XCTAssertEqual(Set(out.map(\.uri)), Set(lib.map(\.uri)))
            XCTAssertEqual(out.count, lib.count)

            var last: [String: Int] = [:]
            for (i, t) in out.dropLast(5).enumerated() { // final few leftovers can't always be spaced
                if let p = last[t.primaryArtist] { worstArtistGap = min(worstArtistGap, i - p - 1) }
                last[t.primaryArtist] = i
            }
            albumBackToBack += zip(out, out.dropFirst()).filter { $0.albumID == $1.albumID }.count
            let tail = out.suffix(40).filter { $0.primaryArtist == "big" }.count
            maxTailShare = max(maxTailShare, Double(tail) / 40)
        }
        XCTAssertGreaterThanOrEqual(worstArtistGap, 3, "4 normally, 3 for the artist that's 20% of the library")
        XCTAssertEqual(albumBackToBack, 0)
        XCTAssertLessThan(maxTailShare, 0.35, "dominant artist piled up at the end")
    }

    func testSeedKeepsLastHeardArtistOffTheTop() {
        let lib = library()
        var rng = SplitMix64(seed: 7)
        let justHeard = lib.first { $0.primaryArtist == "art3" }!
        for _ in 0..<20 {
            let out = ShuffleEngine.spaceOut(lib.shuffled(using: &rng), artistGap: 4, albumGap: 2, seedRecent: [justHeard])
            XCTAssertFalse(out.prefix(4).contains { $0.primaryArtist == "art3" })
        }
    }

    func testWeights() {
        let now = Date()
        let cfg = WeightConfig()
        let old = Track(uri: "a", name: "a", artistIDs: ["x"], artistNames: ["x"], albumID: "x",
                        addedAt: now.addingTimeInterval(-400 * 86_400))
        let fresh = Track(uri: "b", name: "b", artistIDs: ["y"], artistNames: ["y"], albumID: "y",
                          addedAt: now.addingTimeInterval(-2 * 86_400))

        let neverHeard = ShuffleEngine.weight(for: old, stats: TrackStats(), now: now, cfg: cfg)
        let heardYesterday = ShuffleEngine.weight(for: old, stats: TrackStats(lastPlayed: now.addingTimeInterval(-86_400), plays: 1),
                                                  now: now, cfg: cfg)
        let newSong = ShuffleEngine.weight(for: fresh, stats: TrackStats(), now: now, cfg: cfg)
        let skippedLots = ShuffleEngine.weight(for: old, stats: TrackStats(lastPlayed: nil, plays: 0, skips: 3), now: now, cfg: cfg)

        XCTAssertGreaterThan(neverHeard, heardYesterday)
        XCTAssertGreaterThan(newSong, neverHeard, "a newly added song should outrank an old unheard one")
        XCTAssertLessThan(skippedLots, neverHeard / 2)
    }

    func testBuildOrderPutsUnheardFirstAndBuriedLast() {
        let lib = library()
        let unplayed = Array(lib[0..<120])
        let played = Array(lib[120..<190])
        let buried = Array(lib[190...])
        var rng = SplitMix64(seed: 3)
        let order = ShuffleEngine.buildOrder(unplayed: unplayed, played: played, buried: buried, stats: [:],
                                             now: Date(), settings: ShuffleSettings(), rng: &rng)
        XCTAssertEqual(Set(order.prefix(120).map(\.uri)), Set(unplayed.map(\.uri)))
        XCTAssertEqual(Set(order.suffix(10).map(\.uri)), Set(buried.map(\.uri)))
    }

    func testNewSongSurfacesEarly() {
        var lib = library()
        let now = Date()
        lib.append(Track(uri: "spotify:track:NEW", name: "New", artistIDs: ["newart"], artistNames: ["New Artist"],
                         albumID: "newalb", addedAt: now))
        var positions: [Int] = []
        for seed in 0..<200 {
            var rng = SplitMix64(seed: UInt64(seed))
            let order = ShuffleEngine.buildOrder(unplayed: lib, played: [], buried: [], stats: [:], now: now,
                                                 settings: ShuffleSettings(), rng: &rng)
            positions.append(order.firstIndex { $0.uri == "spotify:track:NEW" }!)
        }
        let median = positions.sorted()[positions.count / 2]
        XCTAssertLessThan(median, 70, "random would be ~100 of 201")
    }

    // MARK: Matching and skip detection

    private func song(_ id: String, _ name: String, _ artist: String = "Someone") -> Track {
        Track(uri: id, name: name, artistIDs: [artist], artistNames: [artist], albumID: "alb", addedAt: nil)
    }

    func testMatcherHandlesSpotifySwappingTheTrackID() {
        let matcher = TrackMatcher([song("a", "Song A"), song("b", "Song B"),
                                    song("d1", "Double"), song("d2", "Double")])
        XCTAssertEqual(matcher.match(song("a", "Song A"))?.uri, "a")
        XCTAssertEqual(matcher.match(song("other-id", "song b"))?.uri, "b")
        XCTAssertNil(matcher.match(song("other-id", "Song B", "Someone Else")))
        XCTAssertEqual(matcher.match(song("other-id", "Double"))?.certain, false)
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }
    private var builds: [BuildRecord] {
        [BuildRecord(builtAt: start, uris: (1...12).map { "s\($0)" }, poolSig: "")]
    }
    private func skipped(_ heard: [(String?, Double)], stoppedOn: String? = nil, now: Double = 30,
                         builds other: [BuildRecord]? = nil) -> [String] {
        SkipDetector.skips(heard: heard.map { SkipDetector.Heard(uri: $0.0, at: at($0.1)) },
                           stoppedOn: stoppedOn, now: at(now), builds: other ?? builds, maxJump: 5).map(\.uri)
    }

    func testSkipBetweenTwoFinishedSongs() {
        XCTAssertEqual(skipped([("s1", 3), ("s3", 7)]), ["s2"])
        XCTAssertEqual(skipped([("s1", 3), ("s2", 7)]), [])
    }

    func testSkipJustBeforeStopping() {
        XCTAssertEqual(skipped([("s1", 3)], stoppedOn: "s4", now: 5), ["s2", "s3"])
        XCTAssertEqual(skipped([("s1", 3)], stoppedOn: "s2", now: 5), [])
    }

    func testThingsThatAreNotSkips() {
        XCTAssertEqual(skipped([("s1", 3), ("s9", 7)]), [], "a big jump is picking a song")
        XCTAssertEqual(skipped([("s1", 3), (nil, 5), ("s4", 9)]), [], "an unplaceable song in between")
        XCTAssertEqual(skipped([("s1", 3), ("s3", 90)]), [], "too long between songs")
        let rebuilt = builds + [BuildRecord(builtAt: at(5), uris: (1...12).map { "s\($0)" }, poolSig: "")]
        XCTAssertEqual(skipped([("s1", 3), ("s3", 7)], builds: rebuilt), [], "reshuffled in between")
    }

    func testSameSkipIsIdentifiedOnce() {
        let first = SkipDetector.Heard(uri: "s1", at: at(3))
        let whileStopped = SkipDetector.skips(heard: [first], stoppedOn: "s3", now: at(4), builds: builds, maxJump: 5)
        let afterwards = SkipDetector.skips(heard: [first, SkipDetector.Heard(uri: "s3", at: at(8))],
                                            stoppedOn: nil, now: at(9), builds: builds, maxJump: 5)
        XCTAssertEqual(whileStopped.map(\.after), afterwards.map(\.after))
    }

    func testStateSavedByAnOlderVersionStillLoads() throws {
        let old = Data(#"{"cycle":1,"consumed":{},"builds":[]}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(SourceState.self, from: old).trackNames)
    }
}

import Domain
import Foundation
import Testing

@testable import Spotify

struct PopularityTests {
    @Test func directionIsKeptOutOfSpotifyQueriesAndKeepsDuration() async throws {
        let interpreter = MusicInterpreter(availability: { .onDevice }) { words in
            #expect(words == "trance spatiale")
            return MusicDescription(genre: "trance", mood: "space", alternative: "cosmic")
        }
        let text = "trance spatiale 8 min assez connue"
        let command = try await CadenceCommand.interpret(text)
        #expect(command.action == .style && command.term == text)
        var input = try await TrackSearch(text: command.term).interpreted(by: interpreter)
        #expect(input.query == #"space genre:"trance""#)
        #expect(input.popularityOrder == .popular)
        #expect(input.effectiveDuration == .around(seconds: 480))
        input.setDuration(.atLeast(seconds: 600))
        #expect(input.popularityOrder == .popular)
        #expect(input.effectiveDuration == .atLeast(seconds: 600))
        input.text = "post rock"
        #expect(input.popularityOrder == .relevance)
        for text in [
            "pépites méconnues de trance 8 min", "trance peu connue 8 min",
            "trance 8 min hidden gems", "less known trance 8 min", "trance 8 min moins populaire",
        ] {
            let request = TrackSearch(text: text)
            #expect(request.effectiveDuration == .around(seconds: 480))
            #expect(request.popularityOrder == .rare)
            #expect(request.query == #"genre:"trance""#)
        }
        #expect(try await CadenceCommand.interpret("pépites méconnues").action == .obscure)
        #expect(try await CadenceCommand.interpret("plus connues").action == .popular)
    }

    @Test func literalNamesAndPersonalPlayCommandsAreSeparate() {
        for text in [#""pépites méconnues""#, "artist:Popular", "mes titres les plus écoutés", "Popular", "My most popular"] {
            #expect(TrackSearch(text: text).popularityOrder == .relevance)
        }
        var literal = TrackSearch(text: "trance assez connue")
        literal.asKeywords = true
        #expect(literal.query == "trance assez connue" && literal.popularityOrder == .relevance)
        let suggestion = CadenceCommand.validated(
            .obscure, candidate: "jazz", days: 0, input: "jazz hors des radars 7 min", words: "jazz hors des radars")
        #expect(suggestion.term == "jazz 7 min")
        #expect(CadenceCommand.validated(.popular, candidate: "trance", days: 0, input: "folk", words: "folk").action == .unsupported)
    }

    @Test func genreUnionDeduplicatesTracksAndUsesExactBands() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let rows = [0, 1, 2, 3, 1, 3, 4].map {
            PopularityIndex.posting(row: $0, seconds: $0 == 3 ? 420 : 480, year: $0 == 2 ? 1990 : 2020)
        }
        try rows.withUnsafeBytes { try Data($0).write(to: url) }
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        try PopularityIndex.finish(
            .init(revision: SoundArchive.revision, trackHash: "fixture", rows: 5,
                bands: [.init(start: 0, score: 80), .init(start: 1, score: 10), .init(start: 4, score: 1)],
                styles: ["trance": 0..<4, "progressive trance": 4..<6, "psytrance": 6..<7]), writing: file)
        try file.close()
        let index = try PopularityIndex(at: url, rows: 5, trackHash: "fixture")
        #expect(index.score(at: 0) == 80 && index.score(at: 1) == 10 && index.score(at: 3) == 10)
        #expect(index.score(at: 4) == 1 && index.score(at: 5) == nil)
        let all = try #require(try index.distribution(genre: "Trance", seconds: nil, years: nil))
        #expect(all.count == 4)
        #expect(all.percentile(10) == 0.375)
        #expect(all.percentile(80) == 0.875)
        let filtered = try #require(try index.distribution(genre: "trance", seconds: 450...510, years: 1999...2021))
        #expect(filtered.count == 2)
        #expect(filtered.percentile(10) == 0.25)
        #expect(try index.distribution(genre: "other", seconds: nil, years: nil) == nil)
        #expect(throws: (any Error).self) { try PopularityIndex(at: url, rows: 5, trackHash: "other") }
        try Data([0, 1, 2]).write(to: url)
        #expect(throws: (any Error).self) { try PopularityIndex(at: url, rows: 5, trackHash: "fixture") }
    }

    @Test func unknownScoresStayLastInBothDirections() {
        let values: [TrackPopularity?] = [nil, TrackPopularity(score: 8, reference: nil), TrackPopularity(score: 11, reference: nil)]
        for order in [PopularityOrder.popular, .rare] {
            let sorted = values.sorted { TrackPopularity.precedes($0, $1, order: order) }
            #expect(sorted[2] == nil && sorted[0]?.score == (order == .popular ? 11 : 8))
        }
    }

    @Test func popularityOnlyNudgesNearTiesByDefault() throws {
        let reference = try #require(PopularityDistribution(genre: "trance", counts: Array(repeating: 1, count: 101)))
        func record(_ i: Int, similarity: Float, score: Int?) -> SoundRecord {
            var vector = [Float](repeating: 0, count: 64)
            vector[0] = similarity
            vector[1] = sqrt(1 - similarity * similarity)
            return SoundRecord(
                track: TrackInfo(id: TrackID(String(format: "s%021d", i))!, title: "Song \(i)", artist: "Artist \(i)"),
                tempo: 130, energy: nil, styles: ["trance"], vector: vector, popularity: score)
        }
        let seed = record(0, similarity: 1, score: 2)
        let rows = [
            record(1, similarity: 0.97, score: 4), record(2, similarity: 0.969, score: 98),
            record(3, similarity: 0.91, score: 100), record(4, similarity: 0.99, score: nil),
        ]
        func ranked(_ order: PopularityOrder) -> [String] {
            var mix = DiscoveryMix(
                genres: ["trance"], rules: PickRules(entries: [], at: testStart) { _ in nil },
                anchor: seed.track, order: order, reference: reference)
            mix.add(SoundNeighbors(seed: seed, candidates: rows), for: seed.track)
            return mix.shortlist(limit: 4).map(\.track.title)
        }
        #expect(ranked(.relevance) == ["Song 4", "Song 2", "Song 1", "Song 3"])
        #expect(ranked(.popular) == ["Song 3", "Song 2", "Song 1", "Song 4"])
        #expect(ranked(.rare) == ["Song 1", "Song 2", "Song 3", "Song 4"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CADENCE_EMBEAT_ARCHIVE"] != nil))
    func pinnedArchiveMatchesIndependentParquetCounts() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["CADENCE_EMBEAT_ARCHIVE"]))
        let engine = SoundEngine()
        try await engine.load(root)
        let actual = try await engine.reference(genre: "trance", duration: .around(seconds: 480), filters: .init())
        let distribution = try #require(actual)
        #expect(distribution.count == 24_128)
        #expect(distribution.percentile(14) > 0.89)
        #expect(distribution.percentile(50) >= 1 - 7.0 / 24_128)
        let db = try LocalCatalog(root)
        let data = try db.metadata([0, 1, 212203, 212204, 45059659])
        #expect(data.map(\.popularity) == [100, 98, 50, 49, 1])
        let samples = Dictionary(uniqueKeysWithValues: data.map { ($0.track.id, Optional($0.track)) })
        let ranks = try await engine.ratings(samples, genre: "trance", duration: .around(seconds: 480), filters: .init())
        #expect(data.map { ranks[$0.track.id]?.score } == data.map(\.popularity))
    }
}

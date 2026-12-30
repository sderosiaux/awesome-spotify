import Domain
import Foundation
import Spotify

enum LibraryFixture {
    static let requested: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["CADENCE_TEST_ROOT"] != nil && environment["CADENCE_TEST_LIBRARY"] == "1"
    }()

    private static let recordings: [(title: String, artist: String, tags: [Int], seconds: Int)] = [
        ("Glass Harbor", "Mira Vale", [], 338),
        ("Daylight Signal", "Studio Ember", [], 259),
        ("Slow Parallels", "Noon Array", [], 405),
        ("Paper Satellites", "Aster Fields", [], 212),
        ("Fault Lines", "Eden Slope", [0, 4], 269),
        ("Outer Lane", "Loop House", [1], 354),
        ("Water Table", "Mira Vale", [2, 3], 292),
        ("Counterweight", "Yellow Canal", [0, 1], 381),
        ("Southbound", "Studio Ember", [0, 3], 311),
        ("Constellation Map", "Optic Meadow", [2], 267),
        ("Soft Departure", "Noon Array", [2, 3], 420),
        ("Spiral Stairs", "Aster Fields", [1, 4], 353),
        ("First Ferry", "Loop House", [3], 228),
        ("Long Wave", "Optic Meadow", [1, 3], 528),
        ("The Far Bank", "Eden Slope", [0, 4], 277),
        ("Invisible Paths", "Yellow Canal", [2], 389),
    ]

    static func library(at now: Date) -> Library {
        let activity = TagGroup(name: "Activity")
        let mood = TagGroup(name: "Mood")
        let tags = [
            Tag(name: "Running", groupID: activity.id), Tag(name: "Cycling", groupID: activity.id),
            Tag(name: "Calm", groupID: mood.id), Tag(name: "Warm", groupID: mood.id),
            Tag(name: "Driving", groupID: mood.id),
        ]
        let entries = recordings.enumerated().map { index, record in
            Entry(
                trackID: identifier(index), label: record.title, tagIDs: Set(record.tags.map { tags[$0].id }),
                addedAt: now.addingTimeInterval(-Double(index * 86_400)), provenance: .demo)
        }
        let movement = SmartPlaylist(
            name: "On the move",
            rule: .all([
                .tagsAny([tags[0].id, tags[1].id]), .tagsNone([tags[2].id]),
            ]))
        let gentle = SmartPlaylist(name: "Slow mornings", rule: .all([.tagsAll([tags[2].id])]))
        return Library(
            entries: entries, groups: [activity, mood], tags: tags,
            playlists: [movement, gentle], pins: [.playlist(movement.id), .tag(tags[2].id)])
    }

    static func info(for id: TrackID) -> TrackInfo? {
        guard id.isDemo, let index = Int(id.rawValue.suffix(11)), recordings.indices.contains(index) else { return nil }
        let record = recordings[index]
        return TrackInfo(id: id, title: record.title, artist: record.artist, durationMS: record.seconds * 1_000)
    }

    private static func identifier(_ index: Int) -> TrackID {
        TrackID(String(format: "CadenceDemo%011d", index))!
    }
}

actor FakePlayer: PlaybackController {
    nonisolated let capabilities = PlaybackCapabilities(selectionLimit: Int.max, canSeek: true)
    private var tracks: [TrackInfo] = []
    private var index = 0
    private var playing = false
    private var progress = 0
    private var started = Date()
    init() {}

    func observedState() -> PlaybackState {
        guard !tracks.isEmpty else { return PlaybackState(deviceName: "Demo player") }
        if playing, position >= (tracks[index].durationMS ?? .max) {
            if index + 1 < tracks.count {
                next()
            } else {
                playing = false
                seek(toMS: 0)
            }
        }
        return PlaybackState(track: tracks[index], isPlaying: playing, deviceName: "Demo player", progressMS: position)
    }

    func playTrack(_ id: TrackID) throws { try playSelection([id], startAt: 0) }

    func playSelection(_ ids: [TrackID], startAt index: Int) throws {
        let selection = ids.compactMap(LibraryFixture.info)
        guard ids.indices.contains(index), selection.count == ids.count else {
            throw LibraryError("The demo player only accepts sample tracks.")
        }
        tracks = selection
        self.index = index
        seek(toMS: 0)
        playing = true
    }

    private var position: Int { progress + (playing ? Int(Date().timeIntervalSince(started) * 1_000) : 0) }
    func seek(toMS value: Int) {
        progress = value
        started = Date()
    }
    func toggle() {
        guard !tracks.isEmpty else { return }
        seek(toMS: position)
        playing.toggle()
    }
    func previous() {
        guard !tracks.isEmpty else { return }
        index = (index + tracks.count - 1) % tracks.count
        seek(toMS: 0)
    }
    func next() {
        guard !tracks.isEmpty else { return }
        index = (index + 1) % tracks.count
        seek(toMS: 0)
    }
}

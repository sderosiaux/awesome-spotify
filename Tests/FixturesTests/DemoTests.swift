import Domain
import Fixtures
import Foundation
import Spotify
import Storage
import Testing

@Test func demoSnapshotSurvivesEditsAndNeverAcceptsRealReferences() async throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let library = Demo.library(at: now)
    let demo = try await LibraryStore.open(seed: library)
    let player = FakePlayer()
    let tracks = library.entries.prefix(4).map(\.trackID)
    #expect(library.entries.allSatisfy { $0.trackID.isDemo })
    #expect(library.entries.prefix(4).allSatisfy { $0.tagIDs.isEmpty })
    try await player.playSelection(tracks, startAt: 1)
    try await demo.edit { $0.entries[1].snoozedUntil = now.addingTimeInterval(30 * 86400) }
    let state = await player.observedState()
    #expect(state.track?.id == tracks[1] && state.isPlaying)
    await player.next()
    #expect(await player.observedState().track?.id == tracks[2])
    await player.previous()
    await player.toggle()
    #expect(await !player.observedState().isPlaying)
    let file = try await demo.backup()
    let personal = try await LibraryStore.open()
    await #expect(throws: LibraryError.self) { try await personal.restore(file) }
    await #expect(throws: LibraryError.self) { try await player.playTrack(TrackID(String(repeating: "A", count: 22))!) }
}

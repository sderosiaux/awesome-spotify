import Domain
import Foundation
import Testing

@testable import Spotify

private struct Refused: DesktopEvents {
    func send(_ command: DesktopCommand) throws { throw AppleEvents.error(-1743) }
    func observe() throws -> PlaybackState { throw AppleEvents.error(-1743) }
}

@Test func unavailableDesktopNeverStartsOrChangesTarget() async throws {
    let closed = DesktopPlayback(events: AppleEvents(locate: { nil }))
    let track = TrackID("T" + String(repeating: "0", count: 21))!
    await #expect(throws: DesktopError.closed) { try await closed.observedState() }
    await #expect(throws: DesktopError.closed) { try await closed.playTrack(track) }
    await #expect(throws: DesktopError.singleTrack) { try await closed.playSelection([track, track], startAt: 0) }
    let denied = DesktopPlayback(events: Refused())
    await #expect(throws: DesktopError.permission) { try await denied.playTrack(track) }
    await #expect(throws: DesktopError.permission) { try await denied.observedState() }
    await #expect(throws: SpotifyError.demo) { try await denied.playTrack(TrackID("CadenceDemo00000000000")!) }
}

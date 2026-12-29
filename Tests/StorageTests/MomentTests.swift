import AVFoundation
import Domain
import Foundation
import Testing

@testable import Storage

struct MomentTests {
    private func at(_ song: Int, _ time: Int) -> MomentPoint {
        MomentPoint(track: TrackID(String(format: "M%021d", song))!, milliseconds: time)
    }

    private func contour(at bar: Int, step: Double = 0.5, cutoff: Bool = false) -> MomentProfile {
        var frames = Data()
        for i in 0..<64 {
            let bass: UInt8 = i < bar ? 50 : 236
            let body: UInt8 = cutoff && i < bar ? 30 : 202
            let onset: UInt8 = i == bar ? 255 : 87
            frames.append(contentsOf: [bass, body, 150, onset, body, 0, 0, 0])
        }
        return MomentProfile(
            start: 0, step: step, bpm: 60 / step, duration: 64 * step,
            classified: false, frames: frames)
    }

    @Test func momentMarksKeepThePointSeparateFromTheLeadInAndAccount() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "Moments.sqlite")
        let point = at(1, 261_500)
        #expect(point.clock == "4:21")
        #expect(point.startMS == 254_500)
        #expect(at(1, 3_000).startMS == 0)
        let store = try MomentStore(at: file, owner: "one")
        try await store.mark(point, loved: true, direction: .build, note: "  long   rise  ")
        try await store.mark(at(1, 35_000), loved: false)
        let reopened = try MomentStore(at: file, owner: "one")
        let saved = try await reopened.marks()
        #expect(saved.map(\.loved) == [false, true])
        #expect(saved.last?.note == "long rise")
        #expect(saved.last?.direction == .build)
        try await reopened.mark(at(1, 262_000), loved: false)
        #expect(try await reopened.marks().count == 2)
        try await reopened.mark(point, loved: nil)
        #expect(try await reopened.marks().map(\.point) == [at(1, 35_000)])
        try await reopened.mark(at(1, 38_000), loved: true)
        try await reopened.mark(at(1, 36_500), loved: nil)
        #expect(try await reopened.marks().map(\.point) == [at(1, 35_000)])
        try await store.setProfile(contour(at: 24), for: point.track)
        let next = try MomentStore(at: file, owner: "two")
        #expect(try await next.marks().isEmpty)
        #expect(try await next.profile(for: point.track) == nil)
    }

    @Test func momentSearchMatchesEventsAcrossTemposAndDoesNotInventCues() async throws {
        let db = try MomentStore()
        let source = at(1, 12_900)
        #expect(try await db.matches(from: source, direction: .similar).isEmpty)
        try await db.setProfile(contour(at: 24), for: source.track)
        try await db.setProfile(contour(at: 38, step: 0.4), for: at(2, 0).track)
        try await db.setProfile(contour(at: 28, cutoff: true), for: at(3, 0).track)
        let same = try await db.matches(from: source, direction: .similar)
        #expect(same.first == at(2, 15_200))
        let unrelated = MomentProfile(
            start: 0, step: 0.5, bpm: nil, duration: 32, classified: false,
            frames: Data((0..<(64 * 8)).map { $0 % 8 == 4 ? UInt8(180) : 0 }))
        try await db.setProfile(unrelated, for: at(4, 0).track)
        #expect(try await db.matches(from: source, direction: .similar) == same)
        #expect(!same.contains(where: { $0.track == source.track }))
        #expect(try await db.matches(from: source, direction: .contrast) == [at(3, 14_000)])
        #expect(try await db.matches(from: source, direction: .instrumental).isEmpty)
        #expect(try await db.matches(from: source, direction: .guitars).isEmpty)
        try await db.mark(at(2, 15_300), loved: false)
        #expect(try await db.matches(from: source, direction: .similar).allSatisfy { !$0.overlaps(at(2, 15_200)) })
        try await db.setProfile(nil, for: at(3, 0).track)
        #expect(try await db.matches(from: source, direction: .similar, excluding: [at(2, 0).track]).isEmpty)
        try await db.erase()
        #expect(try await db.marks().isEmpty)
        #expect(try await db.profile(for: source.track) == nil)
    }

    @Test func momentAnalysisFindsSyntheticPulseAndRejectsSilenceOrWrongEdition() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1))
        let n = 22050 * 17
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n)))
        buffer.frameLength = UInt32(n)
        let samples = try #require(buffer.floatChannelData)[0]
        func write() throws {
            let writer = try AVAudioFile(forWriting: url, settings: format.settings)
            try writer.write(from: buffer)
        }
        samples.update(repeating: 0, count: n)
        try write()
        await #expect(throws: MomentError.silent) { try await MomentAnalysis.measure(url, instruments: false) }
        await #expect(throws: MomentError.mismatched) {
            try await MomentProfile.analyze(url, durationMS: 32_000, isrc: nil)
        }
        for start in stride(from: 400, to: n - 700, by: 11025) {
            for i in 0..<700 {
                samples[start + i] = 0.8 * sin(Float(i) * 0.031) * (1 - Float(i) / 700)
            }
        }
        try write()
        let profile = try await MomentProfile.analyze(url, durationMS: 17_000, isrc: nil)
        let bpm = try #require(profile.bpm)
        #expect(abs(bpm - 120) < 2)
        #expect(profile.count >= 32)
        #expect(profile.duration == 17)
    }
}

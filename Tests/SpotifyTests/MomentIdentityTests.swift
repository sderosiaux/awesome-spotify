import Domain
import Foundation
import Testing

@testable import Spotify

struct MomentIdentityTests {
    @Test func momentRecordingCodeIsOptionalAndSurvivesCatalogCaching() throws {
        func decode(_ fields: String) throws -> TrackInfo {
            let json = """
                {"id":"0000000000000000000001","type":"track","name":"Test recording","duration_ms":390000\(fields)}
                """
            return try #require(try Data(json.utf8).spotifyDecoded(TrackDTO.self).track)
        }
        let track = try decode(#","external_ids":{"isrc":"us-abc-24-12345"}"#)
        #expect(track.isrc == "USABC2412345")
        let saved = try JSONEncoder().encode(track)
        #expect(try JSONDecoder().decode(TrackInfo.self, from: saved) == track)
        #expect(try decode(#","external_ids":{"isrc":"unset"}"#).isrc == nil)
        #expect(try decode("").isrc == nil)
    }
}

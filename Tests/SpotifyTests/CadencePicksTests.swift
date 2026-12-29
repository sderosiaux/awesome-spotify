import Domain
import Foundation
import Testing

@testable import Spotify

struct CadencePicksTests {
    private let now = Date(timeIntervalSinceReferenceDate: 2_000_000)

    private func track(_ n: Int, _ title: String, _ artists: String...) -> TrackInfo {
        TrackInfo(
            id: TrackID(String(format: "p%021d", n))!, title: title,
            artist: artists.joined(separator: ", "), credits: artists.map { ArtistCredit(name: $0) })
    }

    private func rules(_ choices: [(TrackInfo, Reaction?)], snoozed: [TrackInfo] = []) -> PickRules {
        let entries =
            choices.map { Entry(trackID: $0.0.id, reaction: $0.1) }
            + snoozed.map { Entry(trackID: $0.id, snoozedUntil: now.addingTimeInterval(10)) }
        return PickRules(entries: entries, at: now) { id in choices.first { $0.0.id == id }?.0 }
    }

    @Test func threeLovedRemixesOutrankTheSameArtistsOriginalsAndInfluenceTheSearch() {
        let likes = [
            track(1, "Harbor - Vale Remix", "Ember", "Vale"),
            track(2, "Orbit (Vale Extended Remix)", "Noon", "Vale"),
            track(3, "Solstice [Vale Remix]", "Array", "Vale"),
        ]
        let dislikes = [track(4, "Daybreak", "Vale"), track(5, "Paths - Original Mix", "Vale")]
        let remix = track(6, "Wild - Vale Remix", "Delta", "Vale")
        let original = track(7, "Arrival", "Vale")
        let neutral = track(8, "Outside", "Unrelated")
        let candidates = [original, neutral, remix]
        let picks = rules(likes.map { ($0, .love) } + dislikes.map { ($0, .pass) })
        let ranked = picks.rank(candidates)
        #expect(ranked.map(\.track.id) == [remix.id, neutral.id, original.id])
        #expect(ranked.first?.reason?.contains("Vale") == true)
        #expect(ranked.first?.reason?.contains(likes[0].title) == true)
        #expect(picks.queries.first == #"artist:"Vale" track:remix"#)
        #expect(!picks.queries.contains(#"artist:"Vale""#))
        let opposite = rules(likes.map { ($0, .pass) } + dislikes.map { ($0, .love) })
        #expect(opposite.rank(candidates).map(\.track.id) == [original.id, neutral.id, remix.id])
        #expect(opposite.queries.first == #"artist:"Vale""#)
    }

    @Test func passingOneMixDoesNotBanOtherVersionsOrOtherArtists() {
        let skip = track(1, "Harbor - Extended Mix", "North")
        let candidates = [
            track(2, "Long - Extended Mix", "North"), track(3, "Cloud - Extended Mix", "West"),
            track(4, "Original Mix", "North"), track(5, "Eclipse (Radio Edit)", "North"),
        ]
        let down = rules([(skip, .pass)])
        #expect(down.rank(candidates).map(\.track) == Array(candidates.dropFirst()) + [candidates[0]])
        #expect(down.queries.isEmpty)
        let reset = rules([(skip, nil)])
        #expect(reset.rank(candidates).map(\.track) == candidates)
    }

    @Test func laterAndSnoozeAreNotVotesAndAlreadyDecidedTracksStayOut() {
        let loved = track(1, "Deep Sea", "Sea")
        let passed = track(2, "Air", "Air")
        let later = track(3, "Long Way", "West")
        let snoozed = track(4, "Rest", "Sea")
        let undecided = track(5, "Day", "West")
        let better = track(6, "Night", "Sea")
        let votes = rules([(loved, .love), (passed, .pass), (later, .later)], snoozed: [snoozed])
        let list = [loved, passed, later, snoozed, undecided, better, better]
        #expect(votes.rank(list).map(\.track) == [better, undecided])
        #expect(votes.queries == [#"artist:"Sea""#])
        #expect(rules([(later, .later)]).rank([better, undecided]).map(\.track) == [better, undecided])
    }

    @Test func remixSuffixWorksEvenWhenItsArtistCreditIsMissing() {
        let loved = track(1, "Ferry (Low Tide Remix)", "Summer")
        let match = track(2, "Day - Low Tide Remix", "Winter")
        let other = track(3, "Water - High Tide Remix", "Autumn")
        let vote = rules([(loved, .love)])
        #expect(vote.rank([other, match]).map(\.track) == [match, other])
        #expect(vote.queries.contains(#"track:"Low Tide Remix""#))
        #expect(!rules([(track(4, "Hour - Extended Remix", "Lane"), .love)]).queries.contains(#"track:"Extended Remix""#))
    }

    @Test func creditIDsDisambiguateNamesAndTiedVotesPreserveTheSourceOrder() {
        var love = track(1, "Wake", "Sun, Rise")
        love.credits = [ArtistCredit(id: "a", name: love.artist)]
        var peer = track(2, "Dusk", "Sun, Rise")
        peer.credits = love.credits
        var homonym = track(3, "Horizon", "Sun, Rise")
        homonym.credits = [ArtistCredit(id: "b", name: love.artist)]
        var pass = track(4, "Mist", "Sun, Rise")
        pass.credits = love.credits
        let first = rules([(love, .love)])
        #expect(first.rank([homonym, peer]).map(\.track) == [peer, homonym])
        #expect(first.queries == [#"artist:"Sun, Rise""#])
        let both = rules([(love, .love), (pass, .pass)])
        #expect(both.rank([homonym, peer]).map(\.track) == [homonym, peer])
    }
}

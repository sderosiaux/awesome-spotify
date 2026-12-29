import Domain
import Foundation
import Testing

private let now = Date(timeIntervalSinceReferenceDate: 700_000_000)
private let track = TrackID("T000000000000000000001")!
private let other = TrackID("T000000000000000000002")!

@Test func reactionsUseTrackIdentityWithoutReplacingPersonalData() throws {
    let tag = Tag(name: "Driving")
    let song = Entry(
        trackID: track, label: "Side A", tagIDs: [tag.id], addedAt: now, snoozedUntil: now.addingTimeInterval(100))
    var library = Library(entries: [song], tags: [tag])
    let remote = Entry(trackID: track, provenance: .provider)
    let new = Entry(trackID: other, provenance: .provider)
    library.setReaction(nil, for: new)
    #expect(library.entries == [song])
    for reaction in Reaction.allCases {
        library.setReaction(reaction, for: remote)
        var expected = song
        expected.reaction = reaction
        #expect(library.results(for: .reaction(reaction), at: now) == [expected])
        #expect(library.results(for: .snoozed, at: now) == [expected])
        #expect(library.results(for: .all, at: now) == [expected])
    }
    library.setReaction(nil, for: remote)
    #expect(library.entries == [song])
    library.setReaction(.love, for: new)
    library.setReaction(nil, for: new)
    #expect(library.entries == [song, new])
    try library.validate()
}

@Test func validatesCanonicalLinksAndBatchLabels() throws {
    let localized = "https://open.spotify.com/intl-fr/track/\(track.rawValue)?si=abc#details"
    #expect(TrackID.parse(localized) == track)
    #expect(TrackID.parse("https://OPEN.SPOTIFY.COM/intl-pt-BR/track/\(other.rawValue)/") == other)
    #expect(TrackID.parse(track.uri) == track)
    #expect(TrackID.parse(track.url.absoluteString) == track)
    let preview = ImportPreview(
        """

          \(localized)    First track
        \(track.uri)
        \(other.uri)\tSecond label
        spotify:episode:\(track.rawValue)
        spotify:track:CadenceDemo00000000001
        """, existing: [], at: now)
    #expect(preview.accepted.map(\.label) == ["First track", "Second label"])
    #expect(preview.accepted.map(\.addedAt) == [now, now])
    #expect(preview.accepted.map(\.trackID) == [track, other])
    #expect(preview.duplicateCount == 1)
    #expect(preview.invalidCount == 2)
    let duplicate = ImportPreview(localized, existing: preview.accepted)
    #expect(duplicate.duplicateCount == 1)
    #expect(duplicate.accepted.isEmpty)

    for input in [
        track.rawValue, track.uri + "?si=x", track.uri + "x", String(track.uri.dropLast()),
        "javascript:alert(1)", "spotify:track:00000000000000000000é", "spotify:playlist:\(track.rawValue)",
        "http://open.spotify.com/track/\(track.rawValue)", "https://open.spotify.com.evil.invalid/track/\(track.rawValue)",
        "https://open.spotify.com@evil.invalid/track/\(track.rawValue)",
        "https://open.spotify.com:443/track/\(track.rawValue)",
        "https://user@open.spotify.com/track/\(track.rawValue)", "https://open.spotify.com/album/\(track.rawValue)",
        "https://open.spotify.com/intl-a/track/\(track.rawValue)", "https://open.spotify.com/track/\(track.rawValue)/bad",
        "https://open.spotify.com//track/\(track.rawValue)",
        "https://open.spotify.com/track/%30\(track.rawValue.dropFirst())",
        "https://open.spotify.com/track/\(track.rawValue)?bad=%xx", "spotify:track:bad; rm",
    ] {
        #expect(TrackID.parse(input) == nil, "Unexpected accepted reference \(input)")
    }
}

@Test func groupedTagNamesUseUnicodeNormalizationAndCaseFolding() throws {
    let group = TagGroup(name: " Mood ")
    let tag = Tag(name: " \tCafe\u{301} \t au    LAIT\n")
    #expect(tag.name == "Café au LAIT")
    let duplicate = Tag(name: "café  AU lait", groupID: group.id)
    var library = Library(groups: [group], tags: [tag, duplicate])
    try library.validate()
    let rule = Rule.tagsAll([duplicate.id])
    let line = rule.explain(Entry(trackID: track), tags: library.tags, groups: library.groups, at: now)
    #expect(line[0].text.contains("Mood › café AU lait"))
    library.tags[1].groupID = nil
    #expect(throws: LibraryError.self) { try library.validate() }
    library.tags[1].groupID = group.id
    library.groups.append(TagGroup(name: "mOoD"))
    #expect(throws: LibraryError.self) { try library.validate() }
    library.groups.removeLast()
    library.tags[0].name = " \t"
    #expect(throws: LibraryError.self) { try library.validate() }
}

@Test func nestedGroupsNegationExplanationsAndStableCoding() throws {
    let focus = Tag(name: "Focus")
    let cycling = Tag(name: "Cycling")
    let entry = Entry(trackID: track, label: "Paper Sky", tagIDs: [focus.id], addedAt: now)
    let rule = Rule.all([
        .any([.tagsAll([cycling.id]), .tagsAny([focus.id])]),
        .not(.any([.labelEmpty, .snoozed(true)])), .tagsNone([cycling.id]), .contains("SKY"), .startsWith("paper"),
    ])
    let list = SmartPlaylist(name: "One", rule: rule)
    try list.validate(tags: [focus, cycling])
    #expect(rule.matches(entry, at: now))
    #expect(list.includeSnoozed)
    let report = rule.explain(entry, tags: [focus, cycling], at: now)
    #expect(report.map(\.passed) == [true, true, false, true, true, false, false, false, true, true, true])
    #expect(report.map(\.depth) == [0, 1, 2, 2, 1, 2, 3, 3, 1, 1, 1])
    #expect(rule.tagIDs == [focus.id, cycling.id])
    let encoded = try JSONEncoder().encode(list)
    #expect(try JSONDecoder().decode(SmartPlaylist.self, from: encoded) == list)
    let otherRules: Rule = .any([.allTracks, .untagged, .within(5), .older(3)])
    #expect(try JSONDecoder().decode(Rule.self, from: JSONEncoder().encode(otherRules)) == otherRules)
    let duplicate = Rule.any([rule, rule])
    #expect(SmartPlaylist(name: "Two", rule: duplicate).results(in: [entry], at: now) == [entry])
    #expect(!Rule.all([.tagsAll([focus.id]), .tagsNone([focus.id])]).matches(entry, at: now))
}

@Test func invalidRulesAreRejected() throws {
    let tag = Tag(name: "Focus")
    for rule: Rule in [
        .all([]), .any([]), .not(.any([])), .tagsAll([]), .tagsAny([]),
        .tagsNone([]), .tagsAll([UUID()]), .within(0), .older(-1), .older(.max), .contains(" "), .startsWith(""),
    ] {
        #expect(throws: LibraryError.self) { try rule.validate(tags: [tag]) }
    }
    for text in [#"{"unknown":true}"#, #"{"untagged":true,"extra":0}"#, #"{"allTracks":false}"#, #"{}"#] {
        #expect(throws: (any Error).self) { try JSONDecoder().decode(Rule.self, from: Data(text.utf8)) }
    }
    var list = SmartPlaylist(name: "Everything", rule: .allTracks)
    list.limit = 0
    #expect(throws: LibraryError.self) { try list.validate(tags: []) }
    list.limit = 1
    list.sort += list.sort
    #expect(throws: LibraryError.self) { try list.validate(tags: []) }
    list.sort.removeLast()
    list.version += 1
    #expect(throws: LibraryError.self) { try list.validate(tags: []) }
}

@Test func mergingDeduplicatesNewlyIdenticalConditionsWithoutDroppingOtherRows() throws {
    let a = Tag(name: "A")
    let b = Tag(name: "B")
    var library = Library(
        tags: [a, b],
        playlists: [
            SmartPlaylist(
                name: "Mixed",
                rule: .all([
                    .tagsAll([a.id]), .tagsAll([b.id]), .within(30), .within(30),
                    .not(.any([.tagsAny([a.id]), .tagsAny([b.id])])),
                ]))
        ])
    #expect(library.mergeWarnings(a.id, into: b.id)[0].contains("exclude"))
    try library.merge(a.id, into: b.id)
    #expect(
        library.playlists[0].rule
            == .all([
                .tagsAll([b.id]), .within(30), .within(30), .not(.any([.tagsAny([b.id])])),
            ]))
}

@Test func elapsedDayBoundariesAndSnoozeAreExact() throws {
    let cutoff = now.addingTimeInterval(86_400)
    let entry = Entry(trackID: track, addedAt: now, snoozedUntil: cutoff)
    let list = SmartPlaylist(name: "Recent", rule: .all([.within(1), .untagged]))
    let library = Library(entries: [entry], playlists: [list])
    #expect(library.results(for: .all, at: now) == [entry])
    #expect(library.results(for: .snoozed, at: now) == [entry])
    #expect(library.results(for: .playlist(list.id), at: now).isEmpty)
    #expect(library.nextBoundary(after: now) == cutoff)
    #expect(library.results(for: .snoozed, at: cutoff).isEmpty)
    #expect(library.results(for: .playlist(list.id), at: cutoff) == [entry])
    #expect(Rule.snoozed(false).matches(entry, at: cutoff))
    #expect(!Rule.older(1).matches(entry, at: cutoff))
    let after = try #require(library.nextBoundary(after: cutoff))
    #expect(after > cutoff)
    #expect(!Rule.within(1).matches(entry, at: after))
    #expect(Rule.older(1).matches(entry, at: after))
    #expect(library.nextBoundary(after: after) == nil)
    #expect(!Rule.within(1).matches(entry, at: now.addingTimeInterval(-1)))
}

@Test func missingLabelsLastSortTieBreakAndLimitAfterFiltering() throws {
    let empty = Entry(trackID: track, addedAt: now)
    let second = Entry(trackID: other, label: "B", addedAt: now)
    let first = Entry(trackID: TrackID("T000000000000000000003")!, label: "A", addedAt: now)
    let hidden = Entry(trackID: TrackID("T000000000000000000004")!, label: "0", addedAt: now, snoozedUntil: .distantFuture)
    var list = SmartPlaylist(name: "Available", rule: .allTracks, sort: [.init(field: .label, direction: .asc)])
    let entries = [empty, second, hidden, first]
    #expect(list.results(in: entries, at: now) == [first, second, empty])
    list.sort[0].direction = .desc
    #expect(list.results(in: entries, at: now) == [second, first, empty])
    list.sort = [.init(field: .addedAt, direction: .desc), .init(field: .label, direction: .asc)]
    list.limit = 1
    #expect(list.results(in: entries, at: now) == [first])
    list.rule = .labelEmpty
    #expect(list.results(in: entries, at: now) == [empty])
    list.rule = .allTracks
    list.sort.removeLast()
    list.limit = nil
    #expect(list.results(in: entries, at: now).map(\.id) == [first.id, second.id, empty.id].sorted())
}

#if !DEBUG
    import Domain
    import Foundation
    import Storage
    import Testing

    @Test func warmPreview() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 730_000_000)
        let tags = (0..<200).map { Tag(name: "Tag \($0)") }
        let entries = (0..<10_000).map { i in
            let assignments = (0..<5).map { tags[(i + 37 * $0) % tags.count].id }
            return Entry(
                trackID: TrackID(String(format: "T%021d", i))!, label: "Track \(i)", tagIDs: Set(assignments),
                addedAt: now.addingTimeInterval(-Double(i % 180) * 86_400),
                snoozedUntil: i.isMultiple(of: 23) ? now.addingTimeInterval(86_400) : nil
            )
        }
        let playlists = (0..<50).map { i in
            SmartPlaylist(
                name: "List \(i)",
                rule: .all([
                    .any([.tagsAny(Set(tags[i..<(i + 10)].map(\.id))), .within(30)]),
                    .not(.tagsAny([tags[150 + i].id])),
                ]))
        }
        let store = try await LibraryStore.open()
        let persisted = try await store.edit { library in
            library = Library(entries: entries, tags: tags, playlists: playlists)
        }
        let library = persisted.library
        var measurements = [Double]()
        var count = 0
        for round in 0..<5 {
            for playlist in library.playlists {
                let start = DispatchTime.now().uptimeNanoseconds
                let results = library.results(for: .playlist(playlist.id), at: now)
                let matches = Set(results.map(\.id))
                let boundary = Library(entries: library.entries, playlists: [playlist]).nextBoundary(after: now)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                if round > 0 { measurements.append(Double(elapsed) / 1_000_000) }
                #expect(boundary != nil)
                count += matches.count
            }
        }
        #expect(count > 0)
        measurements.sort()
        let p95 = measurements[measurements.count * 95 / 100 - 1]
        let median = measurements[measurements.count / 2 - 1]
        print(
            String(
                format:
                    "Warm preview · 10,000 entries · 200 tags · 50 saved rules · 200 samples · p50 %.3f ms · p95 %.3f ms",
                median, p95))
        #expect(p95 < 100)
    }
#endif

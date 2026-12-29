import Domain
import Foundation
import GRDB

/// Only independent reference data, listener input and measurements of the listener's
/// files reach Foundation Models. Provider identifiers are lookup keys, never model input.
public struct RecommendationSeed: Sendable {
    struct Neighbor: Sendable {
        let id: String
        let name: String
        let style: String
    }

    let recording: String?
    let artists: [String]
    public let styles: [String]
    let notes: [String]
    let sound: String?
    let intent: String?
    let neighbors: [Neighbor]

    private static let names: DatabaseQueue? = {
        guard let url = Bundle.module.url(forResource: "MusicNames", withExtension: "sqlite") else { return nil }
        var config = Configuration()
        config.readonly = true
        return try? DatabaseQueue(path: url.path, configuration: config)
    }()

    public static func lookup(
        id: TrackID, credits: [ArtistCredit], notes: [String], sound: String?, intent: String?, genre: String?
    ) async -> Self {
        let styles = await ArtistStyles.hints(for: credits)
        let subject = Set(credits.compactMap(\.id))
        let labels = try? await names?.read { db in
            let title = try String.fetchOne(db, sql: "SELECT name FROM tracks WHERE id=?", arguments: [id.rawValue])
            let performers = try credits.compactMap(\.id).prefix(4).compactMap { id in
                try String.fetchOne(db, sql: "SELECT name FROM artists WHERE id=?", arguments: [id])
            }
            // Clicking a record leaves the original search behind if we can identify the music.
            let needsSearch = title == nil && performers.isEmpty && styles.isEmpty
            let family = needsSearch ? [genre?.nameKey].compactMap { $0 } : styles
            let candidates = nearbyArtists(styles: family, excluding: subject)
            let statement = try db.makeStatement(sql: "SELECT name FROM artists WHERE id=?")
            var neighbors: [Neighbor] = []
            for (key, style) in candidates {
                guard let name = try String.fetchOne(statement, arguments: [key]) else { continue }
                neighbors.append(Neighbor(id: key, name: name, style: style))
                if neighbors.count == 16 { break }
            }
            return (title: title, performers: performers, neighbors: neighbors, needsSearch: needsSearch)
        }
        let fallback = labels?.needsSearch ?? styles.isEmpty
        return Self(
            recording: labels?.title, artists: labels?.performers ?? [], styles: styles,
            notes: notes.map(\.cleanedName).filter { !$0.isEmpty }, sound: sound,
            intent: fallback ? intent ?? genre : nil,
            neighbors: labels?.neighbors ?? [])
    }

    private static let byStyle: [String: [String]] = {
        var result = [String: [String]]()
        for (id, styles) in ArtistStyles.index {
            for style in styles { result[style, default: []].append(id) }
        }
        return result
    }()

    // Rare styles come first. Vary equal candidates so New paths can reach another part of the scene.
    private static func nearbyArtists(styles: [String], excluding: Set<String>) -> [(String, String)] {
        var seen = excluding
        var options: [(String, String, Int)] = []
        for (rank, style) in styles.enumerated() {
            for id in byStyle[style] ?? [] where seen.insert(id).inserted {
                let common = (ArtistStyles.index[id] ?? []).count { styles.contains($0) }
                options.append((id, style, common * styles.count - rank))
            }
        }
        return options.shuffled().sorted { $0.2 > $1.2 }.prefix(32).map { ($0.0, $0.1) }
    }

    var hasTrackContext: Bool {
        recording != nil || !artists.isEmpty || !styles.isEmpty || !notes.isEmpty || sound != nil
    }

    var basis: String {
        if sound != nil { return "Your analysis" }
        if !notes.isEmpty { return "Your notes" }
        if recording != nil { return "This track" }
        if !artists.isEmpty { return "Related artist" }
        if let style = styles.first { return style }
        return "Your search"
    }

    var prompt: String {
        var lines: [String] = []
        if let recording { lines.append("Recording = \(recording)") }
        if !artists.isEmpty { lines.append("Performers = \(artists.joined(separator: ", "))") }
        if !styles.isEmpty { lines.append("Musical styles = \(styles.joined(separator: ", "))") }
        if let sound { lines.append("From the listener's own copy = \(sound)") }
        if !notes.isEmpty { lines.append("Listener notes = \(notes.joined(separator: ", ").prefix(300))") }
        if let intent, !intent.isEmpty { lines.append("Listener request = \(intent.cleanedName.prefix(250))") }
        if !neighbors.isEmpty {
            let names = neighbors.map { "\($0.name) (\((ArtistStyles.index[$0.id] ?? []).joined(separator: ", ")))" }
            lines.append("Candidates with styles\n" + names.joined(separator: "\n"))
        }
        return lines.joined(separator: "\n")
    }
}

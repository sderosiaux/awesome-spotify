import Domain
import Foundation

/// Spotify searches text and genre tags. Descriptions of a sound are search terms, never audio measurements.
struct MusicQuery: Equatable, Sendable {
    let text: String
    let genre: String

    var label: String {
        [text, genre].filter { !$0.isEmpty }.joined(separator: " ")
    }

    // A recognition vocabulary, not an allowlist. genre:"..." also accepts less common tags verbatim.
    private static let genres: Set<String> = [
        "trance", "progressive trance", "uplifting trance", "vocal trance", "psytrance", "goa trance",
        "techno", "melodic techno", "house", "deep house", "progressive house", "tech house", "electronic",
        "edm", "dance", "hardstyle", "drum and bass", "dubstep", "synthwave", "ambient", "downtempo",
        "metal", "black metal", "atmospheric black metal", "death metal", "melodic death metal", "doom metal",
        "power metal", "progressive metal", "symphonic metal", "post metal", "metalcore", "shoegaze",
        "rock", "indie rock", "progressive rock", "post rock", "hard rock", "alternative rock", "punk rock",
        "jazz", "blues", "classical", "soundtrack", "hip hop", "rap", "pop", "indie pop", "soul", "r&b",
        "funk", "disco", "reggae", "country", "folk", "lo fi",
    ]

    private static func descriptors(_ word: String) -> [String] {
        switch word {
        case "quiet", "calme", "doux", "douce", "tranquille": return ["quiet", "chill", "ambient"]
        case "chill", "relax", "relaxant", "relaxante": return ["chill", "ambient"]
        case "atmo", "atmospheric", "atmospherique": return ["atmospheric", "ambient"]
        case "sombre", "dark": return ["dark"]
        case "melodique", "melodic": return ["melodic"]
        case "planant", "planante", "ethereal": return ["ethereal", "ambient"]
        case "energetique", "energique", "energetic": return ["energetic"]
        default:
            // Only correct long descriptors adjacent to a genre. Leave proper names and titles alone.
            for adjective in ["atmospherique", "atmospheric"] where abs(word.count - adjective.count) == 1 {
                if word.difference(from: adjective).count == 1 { return ["atmospheric", "ambient"] }
            }
            return []
        }
    }

    static func readings(of input: String) -> [Self] {
        let raw = input.cleanedName
        let literal = Self(text: raw, genre: "")
        guard !raw.isEmpty, raw.count <= 250 else { return [literal] }
        if let tag = raw.firstMatch(of: #/(?:^|\s)genre:(?:"([^"]+)"|([^\s"]+))(?=\s|$)/#) {
            let value = String(tag.1 ?? tag.2 ?? "").cleanedName
            return [Self(text: raw.replacingCharacters(in: tag.range, with: " ").cleanedName, genre: value)]
        }
        guard !raw.contains(":"), !raw.contains("\"") else { return [literal] }
        let words = raw.split(separator: " ")
        let keys = words.map {
            String($0).nameKey.folding(options: .diacriticInsensitive, locale: nil)
                .replacingOccurrences(of: "-", with: " ")
        }
        for count in stride(from: min(3, words.count), through: 1, by: -1) {
            for start in 0...(words.count - count) {
                let range = start..<(start + count)
                let genre = keys[range].joined(separator: " ")
                guard genres.contains(genre) else { continue }
                let rest = words.indices.filter { !range.contains($0) }
                let keywords = rest.map { words[$0] }.joined(separator: " ")
                if rest.isEmpty { return [Self(text: "", genre: genre)] }
                let moods = rest.count == 1 ? descriptors(keys[rest[0]]) : []
                // An unrecognised combination may be an artist or a title. Keep Spotify's normal ranking first.
                guard let mood = moods.first else { return [literal, Self(text: keywords, genre: genre)] }
                var options = moods.map { Self(text: $0, genre: genre) }
                options.append(Self(text: "\(mood) \(genre)", genre: ""))
                return options
            }
        }
        return [literal]
    }
}

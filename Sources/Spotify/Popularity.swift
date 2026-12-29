import Domain
import Foundation

public enum PopularityOrder: String, CaseIterable, Sendable {
    case relevance, popular, rare
}

/// Explicit popularity phrases are local operators, just like a trailing duration.
/// Keep quoted titles, Spotify field syntax and personal listening history intact.
struct PopularityIntent: Equatable, Sendable {
    let order: PopularityOrder
    let music: String

    init?(_ input: String) {
        let phrase = input.cleanedName
        guard !phrase.isEmpty, phrase.count <= 250, !phrase.contains("\""),
            !phrase.contains("+"), !phrase.contains(#/\p{L}:/#),
            !phrase.contains(#/(?i)\b(mes|mon|my|j'ai|I played|I listened)\b/#)
        else { return nil }
        let rare = #/(?i)(?:^|\s)(?:(?:des? |les )?p[ée]pites? m[ée]connue?s?|(?:les )?moins (?:connue?s?|populaires?)|(?:tr[èe]s )?peu connue?s?|m[ée]connue?s?|hidden gems?|deep cuts?|less(?:er)?[- ]known|least popular)(?=\s|$|[,])/#
        let popular = #/(?i)(?:^|\s)(?:(?:(?:les )?plus |assez |tr[èe]s |bien )?(?:connue?s?|populaires?)|(?:les )?plus [ée]cout[ée]e?s?|(?:most |very |quite )popular|well[- ]known)(?=\s|$|[,])/#
        let match = phrase.firstMatch(of: rare) ?? phrase.firstMatch(of: popular)
        guard let match else { return nil }
        let prefix = phrase[..<match.range.lowerBound]
        var suffix = String(phrase[match.range.upperBound...]).cleanedName
        if prefix.isEmpty {
            suffix = suffix.replacing(#/^(?i:in|de|du|en|dans la|dans le)\s+/#, with: "")
        }
        let rest = (prefix + " " + suffix).trimmingCharacters(in: CharacterSet(charactersIn: " ,")).cleanedName
        let words = String(match.output).cleanedName
        let isRare = words.wholeMatch(of: rare) != nil
        // "Popular" on its own is also a title. Standalone sorting requires an explicit request.
        guard !rest.isEmpty || words.contains(" ") else { return nil }
        if !prefix.isEmpty, let first = suffix.first, !first.isNumber { return nil }
        if prefix.isEmpty, !rest.isEmpty, !words.contains(" "),
            !MusicQuery.readings(of: rest).contains(where: { !$0.genre.isEmpty }) { return nil }
        order = isRare ? .rare : .popular
        music = rest
    }
}

public struct TrackPopularity: Sendable, Equatable {
    /// A historical score, never a play count. Percentile is relative to the requested style
    /// and filters, independent of the number or order of Spotify pages loaded.
    public let score: Int
    public let percentile: Double?
    public let genre: String?
    public let population: Int?

    init(score: Int, reference: PopularityDistribution?) {
        self.score = score
        percentile = reference?.percentile(score)
        genre = reference?.genre
        population = reference?.count
    }

    // All results share one distribution. Comparing raw scores preserves percentile order
    // and breaks ties between scores that fall in the same gap in that distribution.
    public static func precedes(_ lhs: Self?, _ rhs: Self?, order: PopularityOrder) -> Bool {
        guard order != .relevance, let lhs else { return false }
        guard let rhs else { return true }
        return order == .popular ? lhs.score > rhs.score : lhs.score < rhs.score
    }
}

extension TrackFilters {
    var years: ClosedRange<Int>? {
        let years = normalized.year.split(separator: "-").compactMap { Int($0) }
        guard let first = years.first, let last = years.last, first <= last else { return nil }
        return first...last
    }
}

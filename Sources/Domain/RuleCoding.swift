import Foundation

// Exactly one operator per node. Decoding with a string key also catches an unknown
// second operator that an enum-backed CodingKey container would silently skip.
extension Rule: Codable {
    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) throws {
        let node = try decoder.container(keyedBy: Key.self)
        guard node.allKeys.count == 1, let key = node.allKeys.first else {
            throw LibraryError("Each rule needs exactly one operator.")
        }
        switch key.stringValue {
        case "all": self = .all(try node.decode([Rule].self, forKey: key))
        case "any": self = .any(try node.decode([Rule].self, forKey: key))
        case "not": self = .not(try node.decode(Rule.self, forKey: key))
        case "tagsAll": self = .tagsAll(try node.decode(Set<UUID>.self, forKey: key))
        case "tagsAny": self = .tagsAny(try node.decode(Set<UUID>.self, forKey: key))
        case "tagsNone": self = .tagsNone(try node.decode(Set<UUID>.self, forKey: key))
        case "contains": self = .contains(try node.decode(String.self, forKey: key))
        case "startsWith": self = .startsWith(try node.decode(String.self, forKey: key))
        case "within": self = .within(try node.decode(Int.self, forKey: key))
        case "older": self = .older(try node.decode(Int.self, forKey: key))
        case "snoozed": self = .snoozed(try node.decode(Bool.self, forKey: key))
        case "labelEmpty", "untagged", "allTracks":
            guard try node.decode(Bool.self, forKey: key) else { throw LibraryError("Invalid rule value.") }
            self = key.stringValue == "labelEmpty" ? .labelEmpty : key.stringValue == "untagged" ? .untagged : .allTracks
        default: throw LibraryError("This rule uses an unsupported operator.")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var node = encoder.container(keyedBy: Key.self)
        func encode(_ key: String, _ value: some Encodable) throws {
            try node.encode(value, forKey: Key(stringValue: key))
        }
        switch self {
        case .all(let rules): try encode("all", rules)
        case .any(let rules): try encode("any", rules)
        case .not(let rule): try encode("not", rule)
        case .allTracks: try encode("allTracks", true)
        case .tagsAll(let ids): try encode("tagsAll", ids.sorted())
        case .tagsAny(let ids): try encode("tagsAny", ids.sorted())
        case .tagsNone(let ids): try encode("tagsNone", ids.sorted())
        case .untagged: try encode("untagged", true)
        case .contains(let text): try encode("contains", text)
        case .startsWith(let text): try encode("startsWith", text)
        case .labelEmpty: try encode("labelEmpty", true)
        case .within(let days): try encode("within", days)
        case .older(let days): try encode("older", days)
        case .snoozed(let value): try encode("snoozed", value)
        }
    }
}

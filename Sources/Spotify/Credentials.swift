import Foundation
import Security

struct SpotifyCredentials: Codable, Sendable {
    let connection: SpotifyConnection
    let authorizedAt: Date
    var refreshToken: String?

    func expired(at date: Date) -> Bool {
        refreshToken == nil || date.timeIntervalSince(authorizedAt) >= 180 * 86_400
    }
}

protocol CredentialStore: Sendable {
    func load() throws -> SpotifyCredentials?
    func save(_ credentials: SpotifyCredentials) throws
    func remove() throws
}

struct KeychainStore: CredentialStore {
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.cadence.organizer.spotify",
            kSecAttrAccount as String: "personal",
        ]
    }

    func load() throws -> SpotifyCredentials? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
            let value = try? JSONDecoder().decode(SpotifyCredentials.self, from: data)
        else { throw SpotifyError.keychain }
        return value
    }

    func save(_ credentials: SpotifyCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        let values = [kSecValueData as String: data]
        // Updating in place prevents a failed write from removing the old grant.
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw SpotifyError.keychain }
        var record = query
        record[kSecValueData as String] = data
        record[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(record as CFDictionary, nil) == errSecSuccess else { throw SpotifyError.keychain }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SpotifyError.keychain }
    }
}

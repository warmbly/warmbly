import Foundation
import Security

/// A server's "remember this device" token, Keychain-only and offered only to that server and address; it skips just the emailed code.
enum TrustedDeviceStore {
    /// Its own Keychain service, so nothing here touches the session token's items.
    private static let service = "com.warmbly.app.trusted-device"
    /// The server's window (`TrustedDeviceTTL`); it holds from issuance and is never refreshed.
    static let lifetime: TimeInterval = 30 * 24 * 60 * 60
    /// What the server reads at most per logout.
    static let logoutLimit = 16

    /// One remembered sign-in: the server and address it was issued for, and the account that completed it.
    struct Entry: Codable, Sendable {
        var origin: String
        var email: String
        var userID: String
        var token: String
        var expiresAt: Date

        enum CodingKeys: String, CodingKey {
            case origin, email, token
            case userID = "user_id"
            case expiresAt = "expires_at"
        }
    }

    /// The address as the server matches it: trimmed and lowercased.
    static func normalizedEmail(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The token remembered for this exact server and address, if it is still inside its window.
    static func token(origin: String, email: String) -> String? {
        let email = normalizedEmail(email)
        guard !origin.isEmpty, !email.isEmpty else { return nil }
        return live().first { $0.origin == origin && $0.email == email }?.token
    }

    /// Remembers a token the server just issued, replacing any earlier one for the same server and address.
    static func save(token: String, origin: String, email: String, userID: String, issuedAt: Date = .now) {
        let email = normalizedEmail(email)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !origin.isEmpty, !email.isEmpty, !userID.isEmpty, !token.isEmpty, token.count <= 128 else { return }
        forget(origin: origin, email: email)
        let entry = Entry(origin: origin, email: email, userID: userID, token: token, expiresAt: issuedAt.addingTimeInterval(lifetime))
        guard let data = try? JSONEncoder().encode(entry) else { return }
        let insert: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: UUID().uuidString,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        SecItemAdd(insert as CFDictionary, nil)
    }

    /// The live tokens this account holds on this server, for the logout that asks the server to forget them.
    static func tokens(origin: String, userID: String) -> [String] {
        Array(live().filter { $0.origin == origin && $0.userID == userID }.map(\.token).prefix(logoutLimit))
    }

    /// Forgets what was remembered for this server and address (the user opted out).
    static func forget(origin: String, email: String) {
        let email = normalizedEmail(email)
        remove { $0.origin == origin && $0.email == email }
    }

    /// Forgets everything this account holds on this server (sign-out, password change, sign-out everywhere).
    static func forget(origin: String, userID: String) {
        guard !userID.isEmpty else { return }
        remove { $0.origin == origin && $0.userID == userID }
    }

    // MARK: - Keychain

    /// Every entry still inside its window; expired or unreadable ones are deleted on the way.
    private static func live(now: Date = .now) -> [Entry] {
        var kept: [Entry] = []
        for (account, entry) in all() {
            if let entry, entry.expiresAt > now {
                kept.append(entry)
            } else {
                delete(account: account)
            }
        }
        return kept
    }

    private static func remove(where match: (Entry) -> Bool) {
        for (account, entry) in all() where entry.map(match) ?? true {
            delete(account: account)
        }
    }

    /// Each item's Keychain account name and its decoded entry (nil when it cannot be read).
    private static func all() -> [(String, Entry?)] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]]
        else { return [] }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String else { return nil }
            let entry = (item[kSecValueData as String] as? Data).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
            return (account, entry)
        }
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

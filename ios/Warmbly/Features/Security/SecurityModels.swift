import Foundation

/// `GET auth/2fa/status`.
struct TwoFactorStatus: Decodable, Sendable, Equatable {
    var enabled: Bool
    var confirmedAt: Date?
    var recoveryCodesRemaining: Int
    var recoveryCodesTotal: Int

    enum CodingKeys: String, CodingKey {
        case enabled
        case confirmedAt = "confirmed_at"
        case recoveryCodesRemaining = "recovery_codes_remaining"
        case recoveryCodesTotal = "recovery_codes_total"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        confirmedAt = try? c.decodeIfPresent(Date.self, forKey: .confirmedAt)
        recoveryCodesRemaining = try c.decodeIfPresent(Int.self, forKey: .recoveryCodesRemaining) ?? 0
        recoveryCodesTotal = try c.decodeIfPresent(Int.self, forKey: .recoveryCodesTotal) ?? 0
    }
}

/// `POST auth/2fa/enroll/start`: shown once, never stored.
struct TwoFactorEnrollment: Decodable, Sendable, Equatable {
    var secret: String
    var otpauthURI: String
    var issuer: String?
    var account: String?
    var digits: Int?
    var period: Int?

    enum CodingKeys: String, CodingKey {
        case secret, issuer, account, digits, period
        case otpauthURI = "otpauth_uri"
    }

    /// The key in groups of four, the way authenticator apps show it.
    var groupedSecret: String {
        stride(from: 0, to: secret.count, by: 4).map { offset in
            let start = secret.index(secret.startIndex, offsetBy: offset)
            let end = secret.index(start, offsetBy: 4, limitedBy: secret.endIndex) ?? secret.endIndex
            return String(secret[start ..< end])
        }.joined(separator: " ")
    }
}

/// Enrolment confirm and regeneration both answer with a fresh set, once.
struct TwoFactorRecoveryCodes: Decodable, Sendable {
    var recoveryCodes: [String]

    enum CodingKeys: String, CodingKey {
        case recoveryCodes = "recovery_codes"
    }
}

/// An element of `GET auth/passkey/credentials` (a bare array).
struct SecurityPasskey: Decodable, Sendable, Identifiable, Equatable {
    var id: String
    var name: String
    var provider: String?
    var backupState: Bool
    var createdAt: Date?
    var lastUsedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, name, provider
        case backupState = "backup_state"
        case createdAt = "created_at"
        case lastUsedAt = "last_used_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        backupState = try c.decodeIfPresent(Bool.self, forKey: .backupState) ?? false
        createdAt = try? c.decodeIfPresent(Date.self, forKey: .createdAt)
        lastUsedAt = try? c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
    }

    var displayName: String { name.isEmpty ? (provider?.isEmpty == false ? provider! : "Passkey") : name }
}

/// An element of `GET auth/me/identities` (`{data: [...]}`).
struct LinkedIdentity: Decodable, Sendable, Identifiable, Equatable {
    var provider: String
    var label: String
    var email: String?
    var createdAt: Date?
    var lastLoginAt: Date?

    var id: String { provider }

    enum CodingKeys: String, CodingKey {
        case provider, label, email
        case createdAt = "created_at"
        case lastLoginAt = "last_login_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(String.self, forKey: .provider)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? provider.capitalized
        email = try c.decodeIfPresent(String.self, forKey: .email)
        createdAt = try? c.decodeIfPresent(Date.self, forKey: .createdAt)
        lastLoginAt = try? c.decodeIfPresent(Date.self, forKey: .lastLoginAt)
    }

    var symbol: String {
        switch provider {
        case "apple": "applelogo"
        case "google": "g.circle.fill"
        default: "building.columns.fill"
        }
    }
}

/// `GET auth/reauth/methods`, every field the server sends.
struct ReauthOptions: Decodable, Sendable, Equatable {
    struct Provider: Decodable, Sendable, Equatable, Identifiable {
        var id: String
        var label: String
    }

    var password: Bool
    var totp: Bool
    var passkey: Bool
    /// Linked identities the server can re-verify in a browser.
    var providers: [Provider]
    /// Linked identities the server can verify a native ID token for ("apple", "google").
    var nativeProviders: [String]

    enum CodingKeys: String, CodingKey {
        case password, totp, passkey, providers
        case nativeProviders = "native_providers"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        password = try c.decodeIfPresent(Bool.self, forKey: .password) ?? false
        totp = try c.decodeIfPresent(Bool.self, forKey: .totp) ?? false
        passkey = try c.decodeIfPresent(Bool.self, forKey: .passkey) ?? false
        providers = (try? c.decodeIfPresent([Provider].self, forKey: .providers)) ?? []
        nativeProviders = try c.decodeIfPresent([String].self, forKey: .nativeProviders) ?? []
    }
}

/// `GET invitations/lookup?token=`: a safe preview, no ids or permissions.
struct InvitationPreview: Decodable, Sendable, Equatable {
    struct Role: Decodable, Sendable, Equatable {
        var name: String?
    }

    var organizationName: String
    var inviterName: String?
    var email: String
    var roles: [Role]
    var expired: Bool

    enum CodingKeys: String, CodingKey {
        case email, roles, expired
        case organizationName = "organization_name"
        case inviterName = "inviter_name"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        organizationName = try c.decodeIfPresent(String.self, forKey: .organizationName) ?? "a workspace"
        inviterName = try c.decodeIfPresent(String.self, forKey: .inviterName)
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        roles = (try? c.decodeIfPresent([Role].self, forKey: .roles)) ?? []
        expired = try c.decodeIfPresent(Bool.self, forKey: .expired) ?? false
    }
}

/// A token from a pasted dashboard link on its purpose's route (`app_url`), or typed bare; never from anywhere else.
enum PastedToken {
    enum Purpose {
        case invitation
        case passwordReset

        var noun: String {
            switch self {
            case .invitation: "invitation link"
            case .passwordReset: "reset link"
            }
        }
    }

    enum Failure: LocalizedError, Equatable {
        case unreadable(Purpose)
        case otherServer(host: String, expected: String?)
        case wrongKind(Purpose)

        var errorDescription: String? {
            switch self {
            case let .unreadable(purpose):
                return "That doesn't look like an \(purpose == .invitation ? "invitation link" : "password reset link")."
            case let .otherServer(host, expected):
                let here = expected.map { "this app is set to \($0)" } ?? "this server hasn't published its dashboard address"
                return "That link is for \(host), but \(here). Choose that server in Settings first, or paste only the token from the link."
            case let .wrongKind(purpose):
                return "That's a Warmbly link, but not a \(purpose.noun)."
            }
        }
    }

    /// The dashboard address the selected server emails links from, bound to the server it was read from.
    struct LinkBase: Equatable, Sendable {
        var origin: String
        var url: URL?

        var current: Bool { origin == APIClient.originKey() }
    }

    private struct Config: Decodable {
        var appURL: String?
        enum CodingKeys: String, CodingKey { case appURL = "app_url" }
    }

    /// Reads `app_url` from the selected server; nil url when it publishes none.
    static func linkBase(_ api: APIClient) async throws -> LinkBase {
        let origin = APIClient.originKey()
        let config: Config = try await api.get("auth/config", authorized: false)
        let url = config.appURL
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .flatMap { URL(string: $0) }
            .flatMap { ["https", "http"].contains($0.scheme?.lowercased() ?? "") && $0.host() != nil ? $0 : nil }
        return LinkBase(origin: origin, url: url)
    }

    /// Whether the text could be a link or token at all, for enabling the button before anything is checked.
    static func plausible(_ raw: String) -> Bool {
        !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func extract(_ raw: String, for purpose: Purpose, base: URL?) -> Result<String, Failure> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.unreadable(purpose)) }
        guard text.contains("://") else {
            // A bare token has no spaces, slashes or URL punctuation.
            return plainToken(text) ? .success(text) : .failure(.unreadable(purpose))
        }
        guard let link = URLComponents(string: text), let host = link.host?.lowercased(), !host.isEmpty,
              ["https", "http"].contains(link.scheme?.lowercased() ?? ""),
              link.percentEncodedUser == nil, link.percentEncodedPassword == nil
        else {
            return .failure(.unreadable(purpose))
        }
        guard let base, let baseLink = URLComponents(url: base, resolvingAgainstBaseURL: false),
              link.scheme?.lowercased() == baseLink.scheme?.lowercased(),
              host == baseLink.host?.lowercased(),
              effectivePort(link) == effectivePort(baseLink)
        else {
            return .failure(.otherServer(host: host, expected: base?.host()?.lowercased()))
        }
        let basePath = baseLink.path.hasSuffix("/") ? String(baseLink.path.dropLast()) : baseLink.path
        var path = link.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard path.hasPrefix(basePath) else { return .failure(.wrongKind(purpose)) }
        let route = String(path.dropFirst(basePath.count))
        let token: String?
        switch purpose {
        case .invitation:
            switch route {
            case "/invite": token = single("token", in: link.queryItems)
            // The sign-in pages the invite page forwards to carry it as `invite`.
            case "/auth/login", "/auth/register": token = single("invite", in: link.queryItems)
            default: return .failure(.wrongKind(purpose))
            }
        case .passwordReset:
            guard route == "/auth/reset-password/confirm" else { return .failure(.wrongKind(purpose)) }
            // Emailed in the fragment; an older link carried it in the query.
            let sessions = (link.percentEncodedFragment ?? "")
                .split(separator: "&")
                .filter { $0.hasPrefix("session=") }
            // A repeated value is ambiguous, so the link is refused rather than one of them guessed.
            guard sessions.count <= 1 else { return .failure(.unreadable(purpose)) }
            let fromFragment = sessions.first.flatMap { String($0.dropFirst("session=".count)).removingPercentEncoding }
            token = fromFragment ?? single("token", in: link.queryItems)
        }
        guard let token, plainToken(token) else { return .failure(.unreadable(purpose)) }
        return .success(token)
    }

    /// The one value of `name`; nil when it is missing or repeated.
    private static func single(_ name: String, in items: [URLQueryItem]?) -> String? {
        let values = (items ?? []).filter { $0.name == name }
        return values.count == 1 ? values[0].value : nil
    }

    /// A token as the server issues them: printable ASCII without spaces or URL punctuation, and bounded.
    private static func plainToken(_ text: String) -> Bool {
        let separators = CharacterSet(charactersIn: "/?&#:\\\"'<>")
        return !text.isEmpty && text.count <= 2048
            && text.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 0x20 && $0.value < 0x7F && !separators.contains($0) }
    }

    /// The token to send to the selected server, after reading its dashboard address when the text is a link.
    static func checked(_ raw: String, for purpose: Purpose, api: APIClient) async throws -> String {
        var base: URL?
        if raw.contains("://") {
            let read = try await linkBase(api)
            // The server changed while its address was read, so that address says nothing about this one.
            guard read.current else { throw RequestScopeError.serverChanged }
            base = read.url
        }
        return try extract(raw, for: purpose, base: base).get()
    }

    private static func effectivePort(_ components: URLComponents) -> Int? {
        components.port ?? (components.scheme?.lowercased() == "https" ? 443 : components.scheme?.lowercased() == "http" ? 80 : nil)
    }
}

extension APIError {
    /// A request the server answered with "confirm it's you first".
    var needsFreshSignIn: Bool { code == "reauth_required" }
}

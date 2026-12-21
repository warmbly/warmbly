import Foundation

/// A CLI user code read as `cliauth.NormalizeUserCode` does, held to `userCodeAlphabet`.
enum CLIUserCode {
    /// The server's alphabet: no 0/O or 1/I/L.
    static let alphabet = Set("ABCDEFGHJKMNPQRSTUVWXYZ23456789".unicodeScalars)

    enum Problem: Error, Equatable {
        case empty
        case length(Int)
        case character(String)
        case notPlain
    }

    /// `ABCD-EFGH` for exactly eight code symbols with optional spaces, dashes and any case; nothing else is read.
    static func normalize(_ raw: String) -> Result<String, Problem> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        var symbols: [Unicode.Scalar] = []
        for scalar in text.unicodeScalars {
            if scalar == " " || scalar == "-" { continue }
            guard scalar.isASCII, scalar.value >= 0x21, scalar.value < 0x7F else { return .failure(.notPlain) }
            let upper = (0x61...0x7A).contains(scalar.value) ? Unicode.Scalar(scalar.value - 32)! : scalar
            guard alphabet.contains(upper) else { return .failure(.character(String(scalar))) }
            symbols.append(upper)
        }
        guard symbols.count == 8 else { return .failure(.length(symbols.count)) }
        var code = String(String.UnicodeScalarView(symbols[0..<4]))
        code += "-" + String(String.UnicodeScalarView(symbols[4..<8]))
        return .success(code)
    }

    /// Whether the problem is only that typing has not finished yet.
    static func stillTyping(_ problem: Problem) -> Bool {
        switch problem {
        case .empty: true
        case let .length(count): count < 8
        default: false
        }
    }

    static func message(_ problem: Problem) -> String {
        switch problem {
        case .empty:
            "Enter the eight-character code from your terminal."
        case let .length(count):
            "A code has eight characters, and this has \(count). Check it against your terminal."
        case let .character(symbol):
            "“\(symbol)” isn’t used in codes, which leave out 0, O, 1, I and L. Check it against your terminal."
        case .notPlain:
            "Codes use only plain letters and digits. Type it as your terminal shows it."
        }
    }
}

/// What a sign-in decision depends on: member, server, sign-in, workspace and access there (`SessionStore.shellIdentity`).
struct SignInApprovalContext: Equatable, Sendable {
    let userID: String
    let origin: String
    let signIn: Int
    let orgID: String
    let access: String
    let writable: Bool

    @MainActor static func current(_ session: SessionStore) -> SignInApprovalContext? {
        guard session.phase == .ready, !session.isSwitchingOrganization,
              let userID = session.user?.id, let orgID = session.currentOrgID else { return nil }
        return SignInApprovalContext(userID: userID, origin: APIClient.originKey(), signIn: session.clientPreviewSignIn,
                                     orgID: orgID, access: session.shellIdentity, writable: session.workspaceWritable)
    }

    /// Why nothing can be approved from the open workspace, or nil. Both approval routes use the session's real authority there.
    @MainActor static func blocker(_ session: SessionStore) -> String? {
        if session.activeClientPreview != nil {
            return "You’re viewing this workspace as a client. Approving would use your own access, not the client view, so exit the client view first."
        }
        if session.restricted {
            return "Your access in this workspace covers only what’s shared with you, so it can’t approve sign-ins. Switch to a workspace where you have full access."
        }
        return nil
    }

    /// Why the open workspace takes no approvals right now because its reseller paused it, or nil.
    @MainActor static func pausedReason(_ session: SessionStore) -> String? {
        guard !session.workspaceWritable else { return nil }
        let name = session.partnerManaged?.displayName ?? ""
        return "\(name.isEmpty ? "Your provider" : name) paused this workspace, so it can’t approve sign-ins right now."
    }
}

/// Reads an OAuth callback against the app's registered redirect URI, the way `buildRedirect` writes it.
enum OAuthCallback {
    private static let unsafeSchemes: Set<String> = ["javascript", "data", "vbscript", "file", "blob", "about", "filesystem"]
    private static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]
    /// What a query value may carry unescaped; `+`, `&` and `=` are escaped so a form reader gets the value back.
    private static let valueAllowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "+&=;"))

    /// The registered address when it is one the server lets an app register: https, loopback http, or a private-use scheme.
    static func registered(_ raw: String) -> URLComponents? {
        guard let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(), !scheme.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil, formItems(parts) != nil else { return nil }
        let host = parts.host?.lowercased() ?? ""
        switch scheme {
        case "https": return host.isEmpty ? nil : parts
        case "http": return loopbackHosts.contains(host) ? parts : nil
        default:
            // An opaque form (`scheme:payload`) is refused like the server refuses it.
            let rest = raw.dropFirst(scheme.count + 1)
            guard !unsafeSchemes.contains(scheme), rest.hasPrefix("/"), !(host.isEmpty && parts.path.isEmpty) else { return nil }
            return parts
        }
    }

    static func isLoopback(_ parts: URLComponents) -> Bool {
        parts.scheme?.lowercased() == "http" && loopbackHosts.contains(parts.host?.lowercased() ?? "")
    }

    /// Query parameters read as a form, `+` as a space, the way Go's `url.Query` reads them; nil when one is unreadable.
    static func formItems(_ parts: URLComponents) -> [(name: String, value: String)]? {
        guard let query = parts.percentEncodedQuery, !query.isEmpty else { return [] }
        var out: [(name: String, value: String)] = []
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            guard !pair.contains(";") else { return nil }
            let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ part: Substring) -> String? { String(part).replacingOccurrences(of: "+", with: " ").removingPercentEncoding }
            guard let name = decode(halves[0]), let value = halves.count > 1 ? decode(halves[1]) : "" else { return nil }
            out.append((name, value))
        }
        return out
    }

    /// The approval callback when it is the registered address with its own query kept, one `code`, the issuer and the app's state.
    static func approved(_ raw: String, registered base: String, issuer: String, state: String) -> URL? {
        guard !issuer.isEmpty, let expected = registered(base), let parts = URLComponents(string: raw),
              sameTarget(parts, expected), let items = formItems(parts), let kept = formItems(expected) else { return nil }
        func values(_ name: String) -> [String] { items.filter { $0.name == name }.map(\.value) }
        let codes = values("code")
        guard codes.count == 1, !codes[0].isEmpty, values("iss") == [issuer],
              state.isEmpty ? values("state").isEmpty : values("state") == [state] else { return nil }
        let reserved: Set<String> = ["code", "iss", "state"]
        guard same(items.filter { !reserved.contains($0.name) }, kept.filter { !reserved.contains($0.name) }) else { return nil }
        return parts.url
    }

    /// The denial the web sends: the registered address with its own query kept, `error=access_denied`, the issuer and the app's state.
    static func denied(registered base: String, issuer: String, state: String) -> URL? {
        guard !issuer.isEmpty, var parts = registered(base), let kept = formItems(parts) else { return nil }
        var items = kept.filter { !["error", "iss", "state"].contains($0.name) }
        items.append(("error", "access_denied"))
        items.append(("iss", issuer))
        if !state.isEmpty { items.append(("state", state)) }
        let encoded = items.map { item -> String in
            let name = item.name.addingPercentEncoding(withAllowedCharacters: valueAllowed) ?? ""
            let value = item.value.addingPercentEncoding(withAllowedCharacters: valueAllowed) ?? ""
            return name + "=" + value
        }
        parts.percentEncodedQuery = encoded.joined(separator: "&")
        return parts.url
    }

    /// Where the app sends the member, in words.
    static func destination(_ raw: String) -> String {
        guard let parts = registered(raw), let scheme = parts.scheme?.lowercased() else { return "the app" }
        if scheme == "https" { return parts.host?.lowercased() ?? "the app" }
        if isLoopback(parts) { return "an app on this device" }
        return "the \(scheme) app on this device"
    }

    private static func port(_ parts: URLComponents) -> Int? {
        parts.port ?? (parts.scheme?.lowercased() == "https" ? 443 : parts.scheme?.lowercased() == "http" ? 80 : nil)
    }

    private static func sameTarget(_ lhs: URLComponents, _ rhs: URLComponents) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased() && lhs.host?.lowercased() == rhs.host?.lowercased()
            && port(lhs) == port(rhs) && lhs.percentEncodedPath == rhs.percentEncodedPath
            && lhs.user == nil && lhs.password == nil && lhs.fragment == nil
    }

    /// The same parameters in any order, as Go's `Query().Encode()` re-sorts them.
    private static func same(_ lhs: [(name: String, value: String)], _ rhs: [(name: String, value: String)]) -> Bool {
        func key(_ items: [(name: String, value: String)]) -> [String] { items.map { $0.name + "\u{0}" + $0.value }.sorted() }
        return key(lhs) == key(rhs)
    }
}

enum SignInReviewOutcome {
    /// The server refused before acting, or the request never left; anything else may have taken effect.
    static func refused(_ error: Error) -> Bool {
        if error is WorkspaceIssue { return true }
        if let scope = error as? RequestScopeError {
            // Only these are raised before a request leaves; the rest can follow a sent change.
            switch scope {
            case .workspaceSwitching, .workspaceUnconfirmed, .workspaceUnavailable, .busy: return true
            case .signedOut, .serverChanged, .workspaceChanged: return false
            }
        }
        guard let failure = error as? APIError else { return false }
        switch failure {
        case let .server(status, payload):
            // A timeout, a dropped client or a key whose outcome is unknown may have acted.
            guard status < 500, status != 408, status != 499, payload?.code != "idempotency_outcome_unknown" else { return false }
            return true
        case .unauthorized, .rateLimited, .notConfigured: return true
        case let .network(underlying):
            return neverSent(underlying)
        case .decoding: return false
        }
    }

    /// Whether the session is still the member, server and sign-in a decision was made under, even mid-switch.
    @MainActor static func sameMember(_ reviewed: SignInApprovalContext, _ session: SessionStore) -> Bool {
        session.user?.id == reviewed.userID && APIClient.originKey() == reviewed.origin && session.clientPreviewSignIn == reviewed.signIn
    }

    /// Connection failures that happen before any byte of the request is written.
    private static func neverSent(_ error: Error) -> Bool {
        guard let url = error as? URLError else { return false }
        switch url.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .badURL, .unsupportedURL: return true
        default: return false
        }
    }
}

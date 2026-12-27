import Foundation

/// Server configuration, persisted in UserDefaults (thread-safe) so it can be
/// read from any isolation domain without shared mutable state. Values are
/// editable from the sign-in screen's Server sheet.
enum AppConfig {
    static let cloudOrigin = "https://api.warmbly.com"
    static let localOrigin = "http://localhost:8080"
    /// The captcha value local dev backends accept in place of a widget token.
    static let localTurnstileToken = "warmbly-local-turnstile-bypass"

    /// Every build signs in to Warmbly Cloud until someone picks another
    /// server, so one binary serves the SaaS, a self-hosted instance or a
    /// local stack.
    static let defaultOrigin = cloudOrigin
    static let defaultTurnstileToken = ""
    /// The `webcredentials` hosts in Warmbly.entitlements; saved passwords and web sign-in callbacks work only there.
    static let associatedWebHosts: Set<String> = ["app.warmbly.com"]

    private static let serverOriginKey = "server_origin"
    private static let turnstileKey = "turnstile_token"
    private static let realtimeKey = "realtime_origin_override"
    /// Suffix of the key recording which server a per-server option was saved for.
    private static let ownerSuffix = ".server"

    /// Bare origin plus any self-host base path, without the `/v1` APIClient appends; per-server overrides stay with their server.
    static var serverOrigin: String {
        get { UserDefaults.standard.string(forKey: serverOriginKey) ?? defaultOrigin }
        set {
            // Options saved before servers were recorded belong to the server configured until now.
            for key in [turnstileKey, realtimeKey] where UserDefaults.standard.string(forKey: key + ownerSuffix) == nil {
                UserDefaults.standard.set(originKey(serverOrigin), forKey: key + ownerSuffix)
            }
            UserDefaults.standard.set(newValue, forKey: serverOriginKey)
        }
    }

    /// The stored origin when it is one the app can use, else nil (a value an older build accepted).
    static var validServerOrigin: String? {
        try? validateOrigin(serverOrigin).get()
    }

    /// Turnstile value sent on captcha-gated auth calls. In dev the backend
    /// accepts the literal bypass token; production needs a real widget token.
    /// Read only for the server it was saved for.
    static var turnstileToken: String {
        get { scoped(turnstileKey) }
        set { setScoped(newValue, turnstileKey) }
    }

    /// Optional realtime origin override (advanced). Normally the backend's
    /// `/getaway` bootstrap decides where the websocket connects; this swaps
    /// only the scheme/host/port of that URL for split-service self-hosting.
    /// Read only for the server it was saved for, and only in a valid shape.
    static var realtimeOriginOverride: String {
        get {
            let value = scoped(realtimeKey)
            return value.isEmpty ? "" : ((try? validateRealtimeOrigin(value).get()) ?? "")
        }
        set { setScoped(newValue, realtimeKey) }
    }

    private static func scoped(_ key: String) -> String {
        let defaults = UserDefaults.standard
        guard let value = defaults.string(forKey: key), !value.isEmpty else { return "" }
        if let owner = defaults.string(forKey: key + ownerSuffix), owner != originKey(serverOrigin) { return "" }
        return value
    }

    private static func setScoped(_ value: String, _ key: String) {
        let defaults = UserDefaults.standard
        if value.isEmpty {
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: key + ownerSuffix)
        } else {
            defaults.set(value, forKey: key)
            defaults.set(originKey(serverOrigin), forKey: key + ownerSuffix)
        }
    }

    /// The org the user last worked in, re-selected on next launch.
    static var lastOrganizationID: String? {
        get { UserDefaults.standard.string(forKey: "last_org_id") }
        set { UserDefaults.standard.set(newValue, forKey: "last_org_id") }
    }

    /// The web dashboard for a path: the hosted app beside the API, else the
    /// same origin a self-hosted instance serves it from.
    static func dashboardURL(_ path: String) -> URL? {
        guard var origin = validServerOrigin else { return nil }
        if origin.contains("://api.") {
            origin = origin.replacingOccurrences(of: "://api.", with: "://app.")
        } else if origin.hasSuffix("localhost:8080") {
            origin = origin.replacingOccurrences(of: "localhost:8080", with: "localhost:5173")
        }
        return URL(string: origin + path)
    }

    /// Nil while the stored origin is unusable, so nothing is sent until a valid one is chosen.
    static var apiBaseURL: URL? {
        validServerOrigin.flatMap { URL(string: $0) }?.appending(path: "v1")
    }

    /// A comparable origin key: scheme and host lowercased, trailing slashes dropped, base path case kept.
    static func originKey(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        guard let range = value.range(of: "://") else { return value.lowercased() }
        let rest = value[range.upperBound...]
        let authorityEnd = rest.firstIndex(of: "/") ?? rest.endIndex
        return (value[..<authorityEnd]).lowercased() + rest[authorityEnd...]
    }

    /// The key earlier builds used (the whole string lowercased); matched only to adopt their stored values.
    static func legacyOriginKey(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    /// Cleans a user-typed origin: trims, strips trailing slashes, and adds
    /// the missing scheme (http for clearly-local hosts like localhost, LAN
    /// IPs, and .local names; https for everything else).
    static func normalizeOrigin(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        guard !value.isEmpty, !value.contains("://") else { return value }
        let host = value.split(separator: "/").first?.split(separator: ":").first.map { $0.lowercased() } ?? ""
        let isLocal = host == "localhost" || host.hasSuffix(".local")
            || (!host.isEmpty && host.allSatisfy { $0.isNumber || $0 == "." })
        return (isLocal ? "http://" : "https://") + value
    }

    // MARK: - Validation

    /// Why an address was refused, worded for the person typing it.
    enum OriginProblem: Error, Equatable, LocalizedError {
        case empty
        case unreadable
        case scheme
        case insecure
        case credentials
        case queryOrFragment
        case host
        case port
        case path

        var errorDescription: String? {
            switch self {
            case .empty: "Enter your server's address."
            case .unreadable: "That isn't a web address."
            case .scheme: "Use an address that starts with https://."
            case .insecure: "Use https:// for this address. Plain http only works for local addresses."
            case .credentials: "Remove the user name or password from the address."
            case .queryOrFragment: "Remove everything after ? or # from the address."
            case .host: "That address has no valid server name."
            case .port: "That port number isn't valid."
            case .path: "That address has an invalid path."
            }
        }
    }

    /// Hosts ATS allows over plain http (`NSAllowsLocalNetworking`): unqualified, `.local` and IP-literal hosts.
    static func isLocalHost(_ host: String) -> Bool {
        let host = host.lowercased()
        if host.hasPrefix("[") || host.contains(":") { return true }
        if !host.contains(".") || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy(\.isASCII) && part.allSatisfy(\.isNumber) && (Int(part) ?? 256) <= 255
        }
    }

    /// Canonical http(s) origin (host, port, base path; no credentials, query or fragment); plain http only where ATS allows.
    static func validateOrigin(_ raw: String) -> Result<String, OriginProblem> {
        let value = normalizeOrigin(raw)
        guard !value.isEmpty else { return .failure(.empty) }
        return canonical(value, schemes: ["https": true, "http": false], allowsPath: true)
    }

    /// A realtime override: ws(s) or http(s), a host and an optional port, nothing else.
    static func validateRealtimeOrigin(_ raw: String) -> Result<String, OriginProblem> {
        let value = normalizeOrigin(raw)
        guard !value.isEmpty else { return .failure(.empty) }
        return canonical(value, schemes: ["https": true, "wss": true, "http": false, "ws": false], allowsPath: false)
    }

    /// `schemes` maps each allowed scheme to whether it is encrypted.
    private static func canonical(_ value: String, schemes: [String: Bool], allowsPath: Bool) -> Result<String, OriginProblem> {
        guard value.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7F && $0 != "\\" }) else {
            return .failure(.unreadable)
        }
        guard !value.contains("?"), !value.contains("#") else { return .failure(.queryOrFragment) }
        guard let parts = URLComponents(string: value), let scheme = parts.scheme?.lowercased() else {
            return .failure(.unreadable)
        }
        guard let secure = schemes[scheme] else { return .failure(.scheme) }
        guard parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil, !value.contains("@") else {
            return .failure(.credentials)
        }
        guard let host = parts.percentEncodedHost, !host.isEmpty, !host.contains("%") else { return .failure(.host) }
        let bare = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        if host.hasPrefix("[") {
            guard host.hasSuffix("]"), !bare.isEmpty, bare.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) else { return .failure(.host) }
        } else {
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            guard host.count <= 253, labels.allSatisfy({ label in
                !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                    && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }) else { return .failure(.host) }
        }
        if let port = parts.port, !(1 ... 65535).contains(port) { return .failure(.port) }
        // A port that is present but empty or unparseable leaves `port` nil.
        if let start = value.range(of: "://")?.upperBound {
            let authority = value[start...].prefix { $0 != "/" }
            let afterHost = authority.hasPrefix("[") ? authority.drop { $0 != "]" }.dropFirst() : authority.drop { $0 != ":" }
            if !afterHost.isEmpty {
                let digits = afterHost.dropFirst()
                guard afterHost.hasPrefix(":"), !digits.isEmpty, digits.count <= 5, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let port = Int(digits), (1 ... 65535).contains(port) else { return .failure(.port) }
            }
        }
        guard secure || isLocalHost(host) else { return .failure(.insecure) }
        let path = parts.percentEncodedPath
        if !path.isEmpty {
            guard allowsPath else { return .failure(.path) }
            let segments = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~!$&'()*+,;=:%"))
            guard path.hasPrefix("/"), segments.allSatisfy({ segment in
                !segment.isEmpty && segment != "." && segment != ".."
                    && segment.unicodeScalars.allSatisfy { $0.isASCII && allowed.contains($0) }
                    && !segment.lowercased().contains("%2f") && !segment.lowercased().contains("%5c")
            }) else { return .failure(.path) }
        }
        var result = scheme + "://" + host.lowercased()
        if let port = parts.port { result += ":\(port)" }
        return .success(result + path)
    }
}

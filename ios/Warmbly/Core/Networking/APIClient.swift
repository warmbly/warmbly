import Foundation

/// Why a request was stopped before its answer could be used: the caller it belonged to is gone.
enum RequestScopeError: LocalizedError, Equatable {
    /// The account signed out or another one signed in while it ran.
    case signedOut
    /// The server address changed while it ran; nothing is sent to the new one on its behalf.
    case serverChanged
    /// The workspace changed while it ran, so its answer belongs to the one left.
    case workspaceChanged
    /// A workspace switch is under way; a change made now could land in either one.
    case workspaceSwitching
    /// The last switch had no clear answer, so the open workspace is not confirmed.
    case workspaceUnconfirmed
    /// The switch reached a workspace this account is no longer a member of, so none is open.
    case workspaceUnavailable
    /// Another password change or switch is already running.
    case busy

    var errorDescription: String? {
        switch self {
        case .signedOut: "You were signed out, so this was stopped."
        case .serverChanged: "The server changed, so this was stopped."
        case .workspaceChanged: "The workspace changed, so this was stopped. Check the result in that workspace before trying again."
        case .workspaceSwitching: "The workspace is changing. Nothing was sent; try again once it opens."
        case .workspaceUnconfirmed: "Warmbly couldn't confirm which workspace is open. Choose it again to continue."
        case .workspaceUnavailable: "You're no longer a member of that workspace, so it wasn't opened."
        case .busy: "Another change to your session is still running. Try again in a moment."
        }
    }
}

/// The member and workspace a request acts for, captured where the member chose it.
struct WorkspaceOwner: Equatable, Sendable {
    var userID: String
    var orgID: String
}

/// Carried by the calling task, so the check is made against what the caller saw.
enum WorkspaceContext {
    /// Set by a workspace action: its requests reach only the workspace it was chosen in.
    @TaskLocal static var owner: WorkspaceOwner?
    /// Set by the session's own switch: its requests pass the fence it holds.
    @TaskLocal static var switchTicket: Int?
    /// Set by work bound to one sign-in (`APIClient.identity`), as a late system callback is: nothing goes out under another.
    @TaskLocal static var identity: Int?
    /// Set by a multi-step sign-in (`APIClient.originKey()` when it began): nothing it sends reaches another server.
    @TaskLocal static var origin: String?
}

/// Async HTTP client for the Warmbly `/v1` API.
///
/// Owns the token pair: attaches the access token, refreshes it behind a
/// single-flight lock (refresh tokens are strictly single-use server-side),
/// retries exactly once on 401, and signals auth failure so the app can
/// return to the login screen.
///
/// Each request is bound to its sign-in, server and workspace; a late answer after any change is discarded, never retried.
actor APIClient {
    enum Method: String {
        case get = "GET", post = "POST", patch = "PATCH", put = "PUT", delete = "DELETE"
    }

    private var token: AuthToken?
    /// The server the stored token was issued by; it is never sent anywhere else.
    private var tokenOrigin: String?
    private var refreshTask: Task<AuthToken, Error>?
    private let session: URLSession
    /// Called with the identity that replaced the ended sign-in.
    private var authFailureHandler: (@Sendable (Int) -> Void)?
    /// Asked before any request whose content reaches an AI service; it throws while that isn't allowed.
    private var aiGate: (@Sendable () async throws -> Void)?
    /// Whether AI may be used now, for requests that also work without it.
    private var aiAllowed: (@Sendable () async throws -> Bool)?

    /// Bumped whenever the signed-in identity is replaced or ends; a refresh keeps it.
    private var identityEpoch = 0
    /// Bumped whenever the session's workspace may have changed.
    private var workspaceEpoch = 0
    /// The workspace the app has open; nil while none is confirmed, and workspace requests are refused.
    private var openWorkspace: WorkspaceOwner?
    /// The switch holding the fence, if one runs.
    private var switchTicket: Int?
    private var lastSwitchTicket = 0
    private var switchWaiters: [CheckedContinuation<Void, Never>] = []
    /// Workspace changes sent and not yet answered; a switch waits for them so none lands in the next workspace.
    private var changesInFlight = 0
    /// A password change is swapping the session; refreshes and requests wait for its new token.
    private var rotating = false
    private var rotationWaiters: [CheckedContinuation<Void, Never>] = []

    private static let tokenKey = "auth_token"
    private static let tokenOriginKey = "auth_token_origin"

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        // Account data and tokens never reach a shared disk cache.
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Bearer tokens only: no cookie from one server or account rides along with the next.
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config, delegate: SameOriginRedirects(), delegateQueue: nil)
        #if DEBUG
        // Lets scripted simulator runs start signed in (SIMCTL_CHILD_WARMBLY_DEBUG_TOKEN).
        if let raw = ProcessInfo.processInfo.environment["WARMBLY_DEBUG_TOKEN"], !raw.isEmpty {
            KeychainStore.set(raw, for: Self.tokenKey)
            KeychainStore.remove(Self.tokenOriginKey)
        }
        #endif
        if let raw = KeychainStore.get(Self.tokenKey),
           let stored = try? Self.decoder.decode(AuthToken.self, from: Data(raw.utf8)) {
            token = stored
            // Pre-origin tokens belong to the configured server; one under the old lowercase key is adopted when it matches.
            let current = Self.originKey()
            let recorded = KeychainStore.get(Self.tokenOriginKey) ?? current
            tokenOrigin = recorded == AppConfig.legacyOriginKey(AppConfig.serverOrigin) ? current : recorded
        }
    }

    // MARK: - Coders

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        // ISO8601FormatStyle is Sendable, unlike ISO8601DateFormatter.
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let plain = Date.ISO8601FormatStyle()
        decoder.dateDecodingStrategy = .custom { d in
            let container = try d.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = (try? fractional.parse(raw)) ?? (try? plain.parse(raw)) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unparseable date: \(raw)")
        }
        return decoder
    }()

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    // MARK: - Token management

    func onAuthFailure(_ handler: @escaping @Sendable (Int) -> Void) {
        authFailureHandler = handler
    }

    func onAIRequest(_ gate: @escaping @Sendable () async throws -> Void, allowed: @escaping @Sendable () async throws -> Bool) {
        aiGate = gate
        aiAllowed = allowed
    }

    /// True when the server must leave its AI services out of this request.
    private func declinesAI(_ method: Method, _ path: String) async throws -> Bool {
        guard method == .post, AIConsent.isOptional(path) else { return false }
        return try await aiAllowed?() != true
    }

    private static func declineAI(_ request: inout URLRequest) {
        request.setValue("off", forHTTPHeaderField: "X-Warmbly-AI")
    }

    private func passAIGate(_ method: Method, _ path: String) async throws {
        guard method != .get, method != .delete, AIConsent.covers(path) else { return }
        try await aiGate?()
        try Task.checkCancellation()
    }

    /// Only a token from the server configured now counts.
    var hasToken: Bool { usableToken != nil }

    /// The identity requests are bound to; a caller compares it before applying a late answer.
    var identity: Int { identityEpoch }

    private var usableToken: AuthToken? {
        guard let token, tokenOrigin == Self.originKey() else { return nil }
        return token
    }

    /// Installs a sign-in only while its issuing `origin` is still configured and no other sign-in replaced `identity`.
    func installToken(_ newToken: AuthToken, issuedBy origin: String, startedUnder identity: Int? = nil) throws {
        guard origin == Self.originKey() else { throw RequestScopeError.serverChanged }
        if let identity, identity != identityEpoch, usableToken != nil { throw RequestScopeError.signedOut }
        setToken(newToken)
    }

    /// Installs a new sign-in (or none). Everything started under the previous one is discarded.
    func setToken(_ newToken: AuthToken?) {
        identityEpoch += 1
        refreshTask = nil
        resetWorkspaceState()
        store(newToken)
    }

    /// Saves a pair under the server that issued it (`origin`, the configured one by default).
    private func store(_ newToken: AuthToken?, origin issuer: String? = nil) {
        token = newToken
        tokenOrigin = newToken == nil ? nil : (issuer ?? Self.originKey())
        if let newToken, let data = try? Self.encoder.encode(newToken), let origin = tokenOrigin {
            KeychainStore.set(String(decoding: data, as: UTF8.self), for: Self.tokenKey)
            KeychainStore.set(origin, for: Self.tokenOriginKey)
        } else {
            KeychainStore.remove(Self.tokenKey)
            KeychainStore.remove(Self.tokenOriginKey)
        }
    }

    private func validAccessToken() async throws -> String {
        while rotating { await waitForRotation() }
        if let refreshTask { return try await refreshTask.value.accessToken }
        guard let token = usableToken else {
            // No token at all: kick straight to sign-in instead of stranding
            // the screen on an inline "session expired" error.
            failAuth()
            throw APIError.unauthorized(nil)
        }
        // Proactive refresh shortly before expiry, mirroring the web client.
        if token.accessTokenExpiresAt.timeIntervalSinceNow > 30 { return token.accessToken }
        return try await refresh().accessToken
    }

    @discardableResult
    private func refresh() async throws -> AuthToken {
        while rotating { await waitForRotation() }
        if let refreshTask { return try await refreshTask.value }
        guard let current = usableToken else {
            failAuth()
            throw APIError.unauthorized(nil)
        }
        // Don't burn the single-use refresh nonce on a doomed call.
        guard current.refreshTokenExpiresAt.timeIntervalSinceNow > 0 else {
            failAuth()
            throw APIError.unauthorized(nil)
        }
        let identity = identityEpoch
        // Resolved now, in the same actor turn that checked the token's server, so the nonce only ever goes there.
        let origin = Self.originKey()
        let url = try Self.baseURL().appending(path: "auth/refresh")
        let task = Task<AuthToken, Error> { [session] in
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try Self.encoder.encode(["refresh_token": current.refreshToken])
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                // Offline / server down is NOT a dead session.
                throw APIError.network(error)
            }
            guard let http = response as? HTTPURLResponse else { throw APIError.network(URLError(.badServerResponse)) }
            let payload = { try? Self.decoder.decode(APIErrorPayload.self, from: data) }
            switch http.statusCode {
            case 200:
                do {
                    return try Self.decoder.decode(AuthToken.self, from: data)
                } catch {
                    throw APIError.decoding(error)
                }
            case 429:
                throw APIError.rateLimited(retryAfterMs: payload()?.retryAfterMs)
            case 500...:
                // The server failed, not the token; the pair is kept and tried again later.
                throw APIError.server(status: http.statusCode, payload: payload())
            default:
                throw APIError.unauthorized(payload())
            }
        }
        refreshTask = task
        do {
            let fresh = try await task.value
            // A sign-out or another sign-in meanwhile owns the client now; this pair is not adopted.
            guard identity == identityEpoch else { throw RequestScopeError.signedOut }
            refreshTask = nil
            // The old pair is spent, so the new one is kept, labelled with the server that issued it.
            store(fresh, origin: origin)
            guard origin == Self.originKey() else { throw RequestScopeError.serverChanged }
            return fresh
        } catch {
            guard identity == identityEpoch else { throw RequestScopeError.signedOut }
            refreshTask = nil
            guard origin == Self.originKey() else { throw RequestScopeError.serverChanged }
            // Only a refused or unreadable refresh ends the session; offline, throttled or failing servers keep it.
            switch error {
            case APIError.unauthorized, APIError.decoding:
                failAuth()
            default:
                break
            }
            throw error
        }
    }

    /// Ends the sign-in and tells the session which identity replaced it, so a late report never clears a newer one.
    private func failAuth() {
        let hadSession = token != nil
        setToken(nil)
        if hadSession { authFailureHandler?(identityEpoch) }
    }

    // MARK: - Session reissue

    /// Sends a call that ends every session and returns this device's replacement (nil if kept); other requests wait for it.
    func reissuingSession<B: Encodable>(_ path: String, body: B) async throws -> AuthToken? {
        guard !rotating else { throw RequestScopeError.busy }
        let scope = try await makeScope(path, .post)
        let encoded = try Self.encoder.encode(body)
        var retried = false
        while true {
            var request = try buildRequest(.post, path, query: [:], body: encoded, idempotencyKey: nil, scope: scope)
            let access = try await validAccessToken()
            try ensureCurrent(scope)
            guard !rotating else { throw RequestScopeError.busy }
            request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
            rotating = true
            let data: Data
            let http: HTTPURLResponse
            do {
                (data, http) = try await transport(request)
            } catch {
                endRotation()
                throw error
            }
            if http.statusCode == 401, !retried {
                // Nothing changed server-side; the access token had lapsed.
                endRotation()
                retried = true
                // A sign-out or server change meanwhile spends no refresh token on this call's behalf.
                try ensureCurrent(scope)
                _ = try await refresh()
                continue
            }
            defer { endRotation() }
            guard scope.identity == identityEpoch else { throw RequestScopeError.signedOut }
            // The server changed while it ran: its replacement is kept for the server that issued it, and nothing else is touched.
            let sameServer = scope.origin == Self.originKey()
            do {
                try validate(data, http)
            } catch let error as APIError where error.code == "password_changed_sign_in_again" || http.statusCode == 401 {
                // The change landed but this device holds no live session any more.
                guard sameServer else { throw RequestScopeError.serverChanged }
                failAuth()
                throw error
            }
            guard !data.isEmpty else {
                guard sameServer else { throw RequestScopeError.serverChanged }
                return nil
            }
            let fresh: AuthToken
            do {
                fresh = try Self.decoder.decode(AuthToken.self, from: data)
            } catch {
                guard sameServer else { throw RequestScopeError.serverChanged }
                failAuth()
                throw APIError.decoding(error)
            }
            refreshTask = nil
            store(fresh, origin: scope.origin)
            guard sameServer else { throw RequestScopeError.serverChanged }
            return fresh
        }
    }

    private func endRotation() {
        rotating = false
        let waiters = rotationWaiters
        rotationWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func waitForRotation() async {
        await withCheckedContinuation { rotationWaiters.append($0) }
    }

    // MARK: - Workspace switching

    /// Closes the fence (reads wait, changes refused, in-flight changes finish); the returned ticket passes until `endWorkspaceSwitch`.
    func beginWorkspaceSwitch() async throws -> Int {
        guard switchTicket == nil else { throw RequestScopeError.busy }
        lastSwitchTicket += 1
        let ticket = lastSwitchTicket
        switchTicket = ticket
        let identity = identityEpoch
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while changesInFlight > 0 {
            guard identity == identityEpoch, switchTicket == ticket else { throw RequestScopeError.signedOut }
            guard ContinuousClock.now < deadline else {
                endWorkspaceSwitch(ticket)
                throw RequestScopeError.busy
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard identity == identityEpoch, switchTicket == ticket else { throw RequestScopeError.signedOut }
        return ticket
    }

    /// Discards prior workspace requests; once open, requests reach `owner` (none while nil). False if the fence isn't this ticket's.
    @discardableResult
    func commitWorkspaceSwitch(_ ticket: Int, to owner: WorkspaceOwner?) -> Bool {
        guard switchTicket == ticket else { return false }
        workspaceEpoch += 1
        openWorkspace = owner
        return true
    }

    /// Opens the fence. Reads that waited go on only if no commit happened meanwhile.
    func endWorkspaceSwitch(_ ticket: Int) {
        guard switchTicket == ticket else { return }
        switchTicket = nil
        releaseSwitchWaiters()
    }

    /// The open workspace is gone for this member without a switch, as when they were removed from it.
    func closeWorkspace(_ owner: WorkspaceOwner) {
        guard switchTicket == nil, openWorkspace == owner else { return }
        workspaceEpoch += 1
        openWorkspace = nil
    }

    private func resetWorkspaceState() {
        workspaceEpoch += 1
        openWorkspace = nil
        switchTicket = nil
        releaseSwitchWaiters()
    }

    private func releaseSwitchWaiters() {
        let waiters = switchWaiters
        switchWaiters = []
        waiters.forEach { $0.resume() }
    }

    // MARK: - Request scope

    private struct Scope {
        let identity: Int
        let origin: String
        /// The workspace generation it was made under; nil for calls that do not depend on one.
        let workspace: Int?
        /// The switch a session request belongs to, which lets it through that switch's fence.
        var ticket: Int?
        /// A workspace change: refused while a switch runs, and answered before one starts.
        var changes = false
        /// Also allowed while no workspace is open, as the account read before one is chosen.
        var openOptional = false
    }

    /// `GET auth/me`: the account is personal, but its label lists are the session workspace's, so a switch discards it.
    private static func scopedProfileRead(_ path: String, _ method: Method) -> Bool {
        method == .get && path.split(separator: "/") == ["auth", "me"]
    }

    /// Calls that read or change the account or session itself, never one workspace's data.
    private static func workspaceIndependent(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard let first = parts.first else { return true }
        switch first {
        case "auth", "getaway", "invitations":
            return true
        case "organization":
            return parts.count == 1 || parts[1] == "switch"
        case "pool-link":
            // Reading or denying a link code is personal; approve can fall back to the session's workspace, so it stays fenced.
            return parts.count > 1 && (parts[1] == "offer" || (parts[1] == "codes" && parts.last != "approve"))
        default:
            return false
        }
    }

    /// Searches sent as POST for their filters. They change nothing, so they wait for an opening workspace like any read.
    private static let postedReads: Set<String> = [
        "contacts/search", "crm/deals/search", "crm/deals/summary", "crm/tasks/search", "crm/tasks/summary",
    ]

    private static func postedRead(_ path: String) -> Bool {
        postedReads.contains(path.split(separator: "/").joined(separator: "/"))
    }

    private func makeScope(_ path: String, _ method: Method) async throws -> Scope {
        let identity = identityEpoch
        if let bound = WorkspaceContext.identity, bound != identity { throw RequestScopeError.signedOut }
        let origin = Self.originKey()
        if let bound = WorkspaceContext.origin, bound != origin { throw RequestScopeError.serverChanged }
        let profile = Self.scopedProfileRead(path, method)
        guard profile || !Self.workspaceIndependent(path) else {
            return Scope(identity: identity, origin: origin, workspace: nil)
        }
        if let ticket = WorkspaceContext.switchTicket, ticket == switchTicket {
            return Scope(identity: identity, origin: origin, workspace: nil, ticket: ticket)
        }
        // Taken before any wait, so a read held across a switch never answers for the next workspace.
        let scope = Scope(identity: identity, origin: origin, workspace: workspaceEpoch,
                          changes: method != .get && !Self.postedRead(path), openOptional: profile)
        try await admit(scope)
        return scope
    }

    /// Before send: caller current, no switch running (reads wait, changes refused), and the open workspace is the caller's.
    private func admit(_ scope: Scope) async throws {
        try ensureCurrent(scope)
        guard scope.workspace != nil else { return }
        while switchTicket != nil {
            guard !scope.changes else { throw RequestScopeError.workspaceSwitching }
            await waitForSwitch()
            try ensureCurrent(scope)
        }
        // A caller that went away while it waited sends nothing.
        try Task.checkCancellation()
        guard let open = openWorkspace else {
            // Only the account read goes on with none open, and never for an action bound to a workspace.
            guard scope.openOptional, WorkspaceContext.owner == nil else { throw RequestScopeError.workspaceUnconfirmed }
            return
        }
        if let owner = WorkspaceContext.owner, owner != open {
            throw owner.userID == open.userID ? RequestScopeError.workspaceChanged : RequestScopeError.signedOut
        }
    }

    /// After an answer: a read landing mid-switch waits for the outcome; a change belongs to the workspace it was sent in.
    private func accept(_ scope: Scope) async throws {
        try ensureCurrent(scope)
        guard scope.workspace != nil, !scope.changes else { return }
        while switchTicket != nil {
            await waitForSwitch()
            try ensureCurrent(scope)
        }
    }

    private func waitForSwitch() async {
        await withCheckedContinuation { switchWaiters.append($0) }
    }

    private func ensureCurrent(_ scope: Scope) throws {
        guard scope.identity == identityEpoch else { throw RequestScopeError.signedOut }
        guard scope.origin == Self.originKey() else { throw RequestScopeError.serverChanged }
        if let ticket = scope.ticket, ticket != switchTicket { throw RequestScopeError.workspaceChanged }
        if let workspace = scope.workspace, workspace != workspaceEpoch { throw RequestScopeError.workspaceChanged }
    }

    private func beginChange(_ scope: Scope) {
        if scope.changes { changesInFlight += 1 }
    }

    private func endChange(_ scope: Scope) {
        if scope.changes { changesInFlight -= 1 }
    }

    // MARK: - Request building

    /// The configured server as a comparable key: trimmed, lowercased, no trailing slash.
    static func originKey() -> String {
        originKey(for: AppConfig.serverOrigin)
    }

    /// The comparable key of a stored origin string.
    static func originKey(for raw: String) -> String {
        AppConfig.originKey(raw)
    }

    private static func baseURL() throws -> URL {
        guard let url = AppConfig.apiBaseURL else { throw APIError.notConfigured }
        return url
    }

    private func buildRequest(
        _ method: Method,
        _ path: String,
        query: [String: String?],
        body: Data?,
        idempotencyKey: String?,
        scope: Scope
    ) throws -> URLRequest {
        // Built in the same actor turn that confirms the caller's server, so the URL is that server's.
        try ensureCurrent(scope)
        var url = try Self.baseURL()
        for part in path.split(separator: "/") { url.append(path: String(part)) }
        if !query.isEmpty {
            let items = query.compactMap { key, value in value.map { URLQueryItem(name: key, value: $0) } }
            if !items.isEmpty { url.append(queryItems: items) }
        }
        var request = URLRequest(url: url)
        request.httpMethod = method.rawValue
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let idempotencyKey {
            request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        }
        return request
    }

    /// One round trip; a cancelled caller surfaces as cancellation, not as a network failure.
    private func transport(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.network(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.network(URLError(.badServerResponse))
        }
        return (data, http)
    }

    private func execute(_ request: URLRequest, authorized: Bool, scope: Scope) async throws -> (Data, HTTPURLResponse) {
        var request = request
        beginChange(scope)
        defer { endChange(scope) }
        try await admit(scope)
        var used: String?
        if authorized {
            let access = try await validAccessToken()
            try await admit(scope)
            used = access
            request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        }
        let (data, http) = try await transport(request)
        try await accept(scope)

        if http.statusCode == 401, authorized {
            // A refresh or reissue that landed meanwhile already holds a newer token; otherwise refresh once.
            if let current = usableToken?.accessToken, current != used, refreshTask == nil {
                request.setValue("Bearer \(current)", forHTTPHeaderField: "Authorization")
            } else {
                try ensureCurrent(scope)
                _ = try await refresh()
                try ensureCurrent(scope)
                request.setValue("Bearer \(try await validAccessToken())", forHTTPHeaderField: "Authorization")
            }
            try await admit(scope)
            let (retryData, retryHTTP) = try await transport(request)
            try await accept(scope)
            if retryHTTP.statusCode == 401 {
                failAuth()
                throw APIError.unauthorized(try? Self.decoder.decode(APIErrorPayload.self, from: retryData))
            }
            return (retryData, retryHTTP)
        }
        return (data, http)
    }

    private func validate(_ data: Data, _ http: HTTPURLResponse) throws {
        switch http.statusCode {
        case 200 ..< 300:
            return
        case 401:
            throw APIError.unauthorized(try? Self.decoder.decode(APIErrorPayload.self, from: data))
        case 429:
            let payload = try? Self.decoder.decode(APIErrorPayload.self, from: data)
            throw APIError.rateLimited(retryAfterMs: payload?.retryAfterMs)
        default:
            throw APIError.server(
                status: http.statusCode,
                payload: try? Self.decoder.decode(APIErrorPayload.self, from: data)
            )
        }
    }

    /// Routes whose answer waits on a provider, a vendor or a whole file, mirroring the web client's timeouts. `*` is one path segment.
    private static let longRoutes: [(method: Method, segments: [String], seconds: TimeInterval)] = [
        (.post, ["emails", "grants", "google", "finish"], 60),
        (.post, ["emails", "grants", "microsoft", "finish"], 60),
        (.post, ["emails", "grants", "*", "check"], 60),
        (.get, ["emails", "grants", "*", "users"], 60),
        (.post, ["emails", "grants", "*", "connect"], 60),
        (.post, ["emails", "vendors"], 60),
        (.patch, ["emails", "vendors", "*"], 60),
        (.get, ["emails", "vendors", "*", "mailboxes"], 60),
        (.post, ["emails", "vendors", "*", "import"], 60),
        (.post, ["emails", "vendors", "*", "reconnect"], 60),
        (.post, ["emails", "vendors", "graphkit", "link", "complete"], 60),
        (.post, ["emails", "imports"], 60),
        (.post, ["emails", "imports", "preview"], 60),
        (.post, ["emails", "onboarding", "app-password", "*"], 60),
        (.post, ["contacts", "imports", "*", "analyze"], 120),
        (.post, ["contacts", "imports", "*", "start"], 60),
    ]

    private static func routeTimeout(_ method: Method, _ path: String) -> TimeInterval? {
        var segments = path.split(separator: "/").map(String.init)
        if segments.first == "v1" { segments.removeFirst() }
        return longRoutes.first { route in
            route.method == method && route.segments.count == segments.count
                && zip(route.segments, segments).allSatisfy { $0 == "*" || $0 == $1 }
        }?.seconds
    }

    // MARK: - Public surface

    func request<T: Decodable>(
        _ method: Method,
        _ path: String,
        query: [String: String?] = [:],
        bodyData: Data? = nil,
        authorized: Bool = true,
        idempotencyKey: String? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> T {
        try await passAIGate(method, path)
        let withoutAI = try await declinesAI(method, path)
        let scope = try await makeScope(path, method)
        var request = try buildRequest(method, path, query: query, body: bodyData, idempotencyKey: idempotencyKey, scope: scope)
        if withoutAI { Self.declineAI(&request) }
        // A caller's own value wins; otherwise the dashboard's longer allowance for that route, else the session's 30 s.
        if let timeout = timeout ?? Self.routeTimeout(method, path) { request.timeoutInterval = timeout }
        let (data, http) = try await execute(request, authorized: authorized, scope: scope)
        try validate(data, http)
        if data.isEmpty {
            if T.self == EmptyBody.self { return EmptyBody() as! T }
            if T.self == WorkspaceValue.self { return WorkspaceValue.null as! T }
        }
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw APIError.decoding(error)
        }
    }

    func get<T: Decodable>(_ path: String, query: [String: String?] = [:], authorized: Bool = true) async throws -> T {
        try await request(.get, path, query: query, authorized: authorized)
    }

    func post<T: Decodable, B: Encodable>(
        _ path: String,
        body: B,
        query: [String: String?] = [:],
        authorized: Bool = true,
        idempotent: Bool = false
    ) async throws -> T {
        try await request(
            .post, path,
            query: query,
            bodyData: try Self.encoder.encode(body),
            authorized: authorized,
            idempotencyKey: idempotent ? UUID().uuidString : nil
        )
    }

    func post<T: Decodable>(_ path: String, query: [String: String?] = [:], authorized: Bool = true) async throws -> T {
        try await request(.post, path, query: query, authorized: authorized)
    }

    func patch<T: Decodable, B: Encodable>(_ path: String, body: B, idempotent: Bool = false) async throws -> T {
        try await request(
            .patch, path,
            bodyData: try Self.encoder.encode(body),
            idempotencyKey: idempotent ? UUID().uuidString : nil
        )
    }

    func put<T: Decodable, B: Encodable>(_ path: String, body: B) async throws -> T {
        try await request(.put, path, bodyData: try Self.encoder.encode(body))
    }

    func delete<T: Decodable>(_ path: String, query: [String: String?] = [:]) async throws -> T {
        try await request(.delete, path, query: query)
    }

    func delete<T: Decodable, B: Encodable>(_ path: String, body: B) async throws -> T {
        try await request(.delete, path, bodyData: try Self.encoder.encode(body))
    }

    @discardableResult
    func change(_ method: Method, _ path: String, _ fields: WorkspaceDocument = [:], query: [String: String?] = [:],
                timeout: TimeInterval? = nil) async throws -> WorkspaceValue {
        try await request(method, path, query: query, bodyData: try Self.encoder.encode(fields),
                          idempotencyKey: method == .post ? UUID().uuidString : nil, timeout: timeout)
    }


    /// A file part of a multipart upload.
    struct UploadFile {
        var field: String
        var filename: String
        var mimeType: String
        var data: Data
    }

    /// POSTs `multipart/form-data`: text fields plus an optional file.
    func postMultipart<T: Decodable>(_ path: String, fields: [String: String], file: UploadFile? = nil, timeout: TimeInterval = 60) async throws -> T {
        let withoutAI = try await declinesAI(.post, path)
        let scope = try await makeScope(path, .post)
        let boundary = Multipart.boundary()
        var body = Data()
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            body.append(Data(Multipart.fieldHeader(boundary: boundary, name: name).utf8))
            body.append(Data(value.utf8))
            body.append(Data("\r\n".utf8))
        }
        if let file {
            body.append(Data(Multipart.fileHeader(boundary: boundary, field: file.field, filename: file.filename, mimeType: file.mimeType).utf8))
            body.append(file.data)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))

        var request = try buildRequest(.post, path, query: [:], body: body, idempotencyKey: nil, scope: scope)
        if withoutAI { Self.declineAI(&request) }
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        let (data, http) = try await execute(request, authorized: true, scope: scope)
        try validate(data, http)
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw APIError.decoding(error)
        }
    }

    // MARK: - File transfers

    /// A file part read from disk, so a multi-gigabyte upload never sits in memory.
    struct UploadFileURL: Sendable {
        var field: String
        var filename: String
        var mimeType: String
        var url: URL
    }

    /// A downloaded body, in a protected scratch file the caller moves or removes.
    struct DownloadedFile: Sendable {
        var url: URL
        var filename: String?
        var sha256: String?
        var bytes: Int64
        /// The server's `X-Total-Rows` on a successful answer; nil when absent or not a whole non-negative number.
        let totalRows: Int?

        init(url: URL, filename: String?, sha256: String?, bytes: Int64, totalRows: Int? = nil) {
            self.url = url
            self.filename = filename
            self.sha256 = sha256
            self.bytes = bytes
            self.totalRows = totalRows
        }

        /// Strict: ASCII digits only, so a malformed header is never read as a count.
        static func rowCount(_ header: String?) -> Int? {
            guard let raw = header?.trimmingCharacters(in: .whitespaces), !raw.isEmpty, raw.count <= 18,
                  raw.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
            return Int(raw)
        }
    }

    /// Uncached and cookie-free: archives and credentials never reach a shared cache.
    private static let transferSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 60 * 60 * 6
        return URLSession(configuration: config, delegate: SameOriginRedirects(), delegateQueue: nil)
    }()

    /// POSTs `multipart/form-data` with the file streamed from disk; the body is spooled to scratch, never to RAM.
    func uploadMultipartFile<T: Decodable>(
        _ path: String,
        fields: [String: String],
        file: UploadFileURL,
        idempotencyKey: String? = nil,
        boundaryID: UUID? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> T {
        let withoutAI = try await declinesAI(.post, path)
        let scope = try await makeScope(path, .post)
        // One upload intent passes the same boundary on every attempt, so a retry under its key sends identical bytes.
        let boundary = boundaryID.map(Multipart.boundary(for:)) ?? Multipart.boundary()
        let body = try await Self.spool(boundary: boundary, fields: fields, file: file)
        defer { TransferScratch.remove(body) }
        try Task.checkCancellation()

        var request = try buildRequest(.post, path, query: [:], body: nil, idempotencyKey: idempotencyKey, scope: scope)
        if withoutAI { Self.declineAI(&request) }
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300

        let delegate = progress.map { TransferProgressDelegate(progress: $0) }
        var (data, http) = try await sendUpload(request, from: body, delegate: delegate, scope: scope)
        if http.statusCode == 401 {
            try ensureCurrent(scope)
            _ = try await refresh()
            (data, http) = try await sendUpload(request, from: body, delegate: delegate, scope: scope)
            if http.statusCode == 401 {
                failAuth()
                throw APIError.unauthorized(try? Self.decoder.decode(APIErrorPayload.self, from: data))
            }
        }
        try validate(data, http)
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw APIError.decoding(error)
        }
    }

    /// Off the actor, and cancelled with the caller, so a large copy neither blocks other requests nor outlives a cancel.
    private static func spool(boundary: String, fields: [String: String], file: UploadFileURL) async throws -> URL {
        try TransferScratch.multipartBody(boundary: boundary, fields: fields, file: file)
    }

    private func sendUpload(_ request: URLRequest, from file: URL, delegate: TransferProgressDelegate?, scope: Scope) async throws -> (Data, HTTPURLResponse) {
        var request = request
        beginChange(scope)
        defer { endChange(scope) }
        try await admit(scope)
        let access = try await validAccessToken()
        try await admit(scope)
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.transferSession.upload(for: request, fromFile: file, delegate: delegate)
        } catch let error as APIError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw APIError.network(error)
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.network(URLError(.badServerResponse)) }
        try await accept(scope)
        return (data, http)
    }

    /// GETs a file straight to a protected scratch file. Cancelling the calling task cancels the transfer.
    func downloadFile(_ path: String, query: [String: String?] = [:], progress: (@Sendable (Double) -> Void)? = nil) async throws -> DownloadedFile {
        try await downloadFile(path, query: query, body: nil, progress: progress)
    }

    /// Streams a file answer to protected scratch; a `body` is POSTed as JSON but fenced like a read. Cancellable.
    func downloadFile(_ path: String, query: [String: String?] = [:], body: WorkspaceDocument?,
                      progress: (@Sendable (Double) -> Void)? = nil) async throws -> DownloadedFile {
        let scope = try await makeScope(path, .get)
        var request = try buildRequest(body == nil ? .get : .post, path, query: query,
                                       body: try body.map { try Self.encoder.encode($0) }, idempotencyKey: nil, scope: scope)
        request.timeoutInterval = 300
        let delegate = progress.map { TransferProgressDelegate(progress: $0) }

        let first = try await sendDownload(request, delegate: delegate, scope: scope)
        var (file, http) = (first.0, first.1)
        if http.statusCode == 401 {
            TransferScratch.remove(file)
            // A refresh or reissue that landed meanwhile already holds a newer token; otherwise refresh once.
            try ensureCurrent(scope)
            if usableToken?.accessToken == first.2 || refreshTask != nil { _ = try await refresh() }
            try ensureCurrent(scope)
            (file, http, _) = try await sendDownload(request, delegate: delegate, scope: scope)
            if http.statusCode == 401 {
                let data = TransferScratch.head(file)
                TransferScratch.remove(file)
                failAuth()
                throw APIError.unauthorized(try? Self.decoder.decode(APIErrorPayload.self, from: data))
            }
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let data = TransferScratch.head(file)
            TransferScratch.remove(file)
            try validate(data, http)
            throw APIError.network(URLError(.badServerResponse))
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        return DownloadedFile(
            url: file,
            filename: Self.attachmentName(http.value(forHTTPHeaderField: "Content-Disposition")),
            sha256: http.value(forHTTPHeaderField: "X-Archive-SHA256"),
            bytes: size,
            totalRows: DownloadedFile.rowCount(http.value(forHTTPHeaderField: "X-Total-Rows"))
        )
    }

    /// Returns the access token it sent, so a 401 can tell a spent token from one already replaced.
    private func sendDownload(_ request: URLRequest, delegate: TransferProgressDelegate?, scope: Scope) async throws -> (URL, HTTPURLResponse, String) {
        var request = request
        try await admit(scope)
        let access = try await validAccessToken()
        try await admit(scope)
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        let kept: URL
        let response: URLResponse
        do {
            let (location, answer) = try await Self.transferSession.download(for: request, delegate: delegate)
            // The system removes its own file when this returns, so it moves into protected scratch now.
            kept = try TransferScratch.adopt(location)
            response = answer
        } catch let error as APIError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw APIError.network(error)
        }
        guard let http = response as? HTTPURLResponse else {
            TransferScratch.remove(kept)
            throw APIError.network(URLError(.badServerResponse))
        }
        do {
            try await accept(scope)
        } catch {
            // An archive from the workspace or account left behind never reaches the new one.
            TransferScratch.remove(kept)
            throw error
        }
        return (kept, http, access)
    }

    /// The server's file name, stripped to a safe last path component.
    private static func attachmentName(_ disposition: String?) -> String? {
        guard let disposition, let range = disposition.range(of: "filename=") else { return nil }
        let raw = disposition[range.upperBound...].split(separator: ";").first.map(String.init) ?? ""
        let name = Multipart.safeFilename(raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")), fallback: "")
        return name.isEmpty || name.hasPrefix(".") ? nil : name
    }

    // MARK: - Server-sent events

    /// POSTs and streams the response as SSE, yielding each `data:` payload.
    /// Auth mirrors `execute` (token attached, one refresh + retry on 401);
    /// cancelling the consuming task aborts the request, which cancels the
    /// run server-side. The long timeout covers slow multi-tool agent runs.
    /// A sign-out, server change or workspace switch ends the stream.
    func stream<B: Encodable>(_ path: String, body: B) async throws -> AsyncThrowingStream<Data, Error> {
        try await passAIGate(.post, path)
        let scope = try await makeScope(path, .post)
        var request = try buildRequest(.post, path, query: [:], body: try Self.encoder.encode(body), idempotencyKey: nil, scope: scope)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 600

        var (bytes, http) = try await openStream(request, scope: scope)
        if http.statusCode == 401 {
            try ensureCurrent(scope)
            _ = try await refresh()
            (bytes, http) = try await openStream(request, scope: scope)
            if http.statusCode == 401 {
                failAuth()
                throw APIError.unauthorized(nil)
            }
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            // Error responses are plain JSON; drain a bounded body for the payload.
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > 64 * 1024 { break }
            }
            try validate(data, http)
            throw APIError.network(URLError(.badServerResponse))
        }

        return AsyncThrowingStream { continuation in
            let reader = Task {
                do {
                    for try await line in bytes.lines {
                        // The reader runs on this actor, so the check is synchronous.
                        try self.ensureCurrent(scope)
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        guard !payload.isEmpty else { continue }
                        continuation.yield(Data(payload.utf8))
                    }
                    continuation.finish()
                } catch let error as RequestScopeError {
                    continuation.finish(throwing: error)
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: APIError.network(error))
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }


    /// The run's workspace is fixed once the server answers, so a change is counted only until then.
    private func openStream(_ request: URLRequest, scope: Scope) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        var request = request
        beginChange(scope)
        defer { endChange(scope) }
        try await admit(scope)
        let access = try await validAccessToken()
        try await admit(scope)
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.network(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.network(URLError(.badServerResponse))
        }
        try await accept(scope)
        return (bytes, http)
    }
}

/// Reports a transfer's fraction done from the task's own byte counts.
final class TransferProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let progress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var observation: NSKeyValueObservation?

    init(progress: @escaping @Sendable (Double) -> Void) {
        self.progress = progress
    }

    /// Follows the task's own `Progress`, which covers both directions.
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let report = progress
        let observer = task.progress.observe(\.fractionCompleted, options: [.new]) { item, _ in
            report(min(1, max(0, item.fractionCompleted)))
        }
        lock.withLock { observation = observer }
    }

    deinit { observation?.invalidate() }
}

/// Transfer scratch files: in Caches/transfers, complete file protection, excluded from backup, removed after use.
enum TransferScratch {
    static var directory: URL {
        get throws {
            let base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            var dir = base.appending(path: "transfers", directoryHint: .isDirectory)
            if !FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                        attributes: [.protectionKey: FileProtectionType.complete])
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? dir.setResourceValues(values)
            }
            return dir
        }
    }

    /// A new, empty, protected file in its own folder, so a caller can name it without clashing.
    static func newFile(named name: String = "body") throws -> URL {
        let folder = try directory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        let url = folder.appending(path: name)
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                             attributes: [.protectionKey: FileProtectionType.complete]) else {
            try? FileManager.default.removeItem(at: folder)
            throw CocoaError(.fileWriteUnknown)
        }
        return url
    }

    /// Moves a system-owned temporary file into scratch before the system deletes it.
    static func adopt(_ location: URL) throws -> URL {
        let target = try newFile(named: "download")
        do {
            try FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: target.path)
            return target
        } catch {
            remove(target)
            throw error
        }
    }

    /// Removes a scratch file and the folder it was made in.
    static func remove(_ url: URL) {
        let folder = url.standardizedFileURL.deletingLastPathComponent()
        guard let root = try? directory, UUID(uuidString: folder.lastPathComponent) != nil,
              folder.deletingLastPathComponent().pathComponents == root.standardizedFileURL.pathComponents else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Clears scratch left by a transfer the app was killed in the middle of.
    static func purge(olderThan age: TimeInterval = 3600) {
        guard let root = try? directory,
              let items = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for item in items where UUID(uuidString: item.lastPathComponent) != nil {
            guard let modified = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            if Date().timeIntervalSince(modified) > age { try? FileManager.default.removeItem(at: item) }
        }
    }

    /// The first bytes of a file, enough for a JSON error body.
    static func head(_ url: URL, limit: Int = 64 * 1024) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: limit)) ?? Data()
    }

    /// Writes a multipart body to scratch, copying the file part in chunks.
    static func multipartBody(boundary: String, fields: [String: String], file: APIClient.UploadFileURL) throws -> URL {
        let target = try newFile()
        do {
            let out = try FileHandle(forWritingTo: target)
            defer { try? out.close() }
            func write(_ string: String) throws { try out.write(contentsOf: Data(string.utf8)) }
            for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
                try write(Multipart.fieldHeader(boundary: boundary, name: name) + value + "\r\n")
            }
            try write(Multipart.fileHeader(boundary: boundary, field: file.field, filename: file.filename, mimeType: file.mimeType))
            let scoped = file.url.startAccessingSecurityScopedResource()
            defer { if scoped { file.url.stopAccessingSecurityScopedResource() } }
            let input = try FileHandle(forReadingFrom: file.url)
            defer { try? input.close() }
            while true {
                try Task.checkCancellation()
                guard let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
                try out.write(contentsOf: chunk)
            }
            try write("\r\n--\(boundary)--\r\n")
            return target
        } catch {
            remove(target)
            throw error
        }
    }
}

/// Follows a redirect only within the origin it was sent to, so a token or body never leaves for another host.
final class SameOriginRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let from = task.originalRequest?.url
        let to = request.url
        let sameOrigin = from?.scheme?.lowercased() == to?.scheme?.lowercased()
            && from?.host?.lowercased() == to?.host?.lowercased()
            && from?.port == to?.port
        // The 3xx answer reaches the caller instead, which reports it as an error.
        completionHandler(sameOrigin ? request : nil)
    }
}

/// Multipart headers built only from values that cannot break out of their line or quotes.
enum Multipart {
    static func boundary() -> String { boundary(for: UUID()) }

    /// Built only from a UUID, so nothing caller-chosen reaches the Content-Type header.
    static func boundary(for id: UUID) -> String { "warmbly-\(id.uuidString)" }

    static func fieldHeader(boundary: String, name: String) -> String {
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(token(name))\"\r\n\r\n"
    }

    static func fileHeader(boundary: String, field: String, filename: String, mimeType: String) -> String {
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(token(field))\"; filename=\"\(safeFilename(filename))\"\r\nContent-Type: \(mime(mimeType))\r\n\r\n"
    }

    /// A field name: printable ASCII without quotes, backslashes or separators.
    private static func token(_ raw: String) -> String {
        let kept = raw.unicodeScalars.filter { $0.isASCII && $0.value > 0x20 && $0.value < 0x7F && !"\"\\;".unicodeScalars.contains($0) }
        let name = String(String.UnicodeScalarView(kept))
        return name.isEmpty ? "field" : String(name.prefix(100))
    }

    /// The last path component of an untrusted name, without control characters, quotes or separators, and length-capped.
    static func safeFilename(_ raw: String, fallback: String = "file") -> String {
        let flattened = raw.replacingOccurrences(of: "\\", with: "/")
        let last = flattened.split(separator: "/").last.map(String.init) ?? ""
        let kept = last.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
                && !CharacterSet.illegalCharacters.contains(scalar)
                && !"\"\r\n:*?<>|".unicodeScalars.contains(scalar)
                && scalar.properties.generalCategory != .format
        }
        var name = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.count > 180 {
            let ext = (name as NSString).pathExtension
            let stem = String((name as NSString).deletingPathExtension.prefix(ext.isEmpty || ext.count > 16 ? 180 : 179 - ext.count))
            name = ext.isEmpty || ext.count > 16 ? stem : stem + "." + ext
        }
        return name.isEmpty ? fallback : name
    }

    /// A declared type of the form `type/subtype`, else the generic binary type.
    static func mime(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespaces).lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789!#$&^_.+-")
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, value.count <= 127,
              parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(allowed.contains) })
        else { return "application/octet-stream" }
        return value
    }
}

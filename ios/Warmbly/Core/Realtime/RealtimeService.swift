import Foundation
import Observation
import os

/// Cache-invalidation domains. Views watch `realtime.pulse(for:)` and reload
/// when the counter bumps — the iOS analog of the web's AUDIT_CREATED spine.
enum RealtimeDomain: String, CaseIterable, Sendable {
    case unibox, campaigns, contacts, emailAccounts, analytics, team
    case templates, crm, meetings, automations, integrations, apiKeys
    case settings, notifications, audit, billing, me, ai
    /// Hosted forms and their submissions.
    case forms
    /// Social accounts, connect sessions, the GraphKit link, conversations and LinkedIn imports.
    case social
    /// Agency clients, staff, brand and client reports.
    case agency
    /// Purchased domains and mailboxes and their orders.
    case store
    /// Mailbox imports, admin grants, vendor accounts, sign-in and client connect links, sending-domain setup.
    case mailboxAccess
    /// Progress beats of background imports (contacts, mailboxes, LinkedIn).
    case imports
    /// AI contact research runs.
    case research
    /// Lead finder searches and saved leads.
    case leads
    case advisor
    /// Inbox placement tests, monitors and seeds.
    case placement

    /// The domains whose pulse means a read of the API path `raw` may have changed.
    static func domains(forPath raw: String) -> Set<RealtimeDomain> {
        var parts = raw.split(separator: "?").first.map { $0.split(separator: "/").map(String.init) } ?? []
        if parts.first == "api" { parts.removeFirst() }
        if parts.first == "v1" { parts.removeFirst() }
        guard let head = parts.first else { return [] }
        let second = parts.count > 1 ? parts[1] : ""
        switch head {
        case "unibox": return [.unibox]
        case "campaigns": return [.campaigns]
        case "segments": return [.contacts, .campaigns]
        case "contacts":
            if second == "imports" { return [.contacts, .imports] }
            if second == "research" || parts.contains("research") { return [.contacts, .research] }
            return [.contacts]
        case "suppressions": return [.contacts]
        case "emails":
            switch second {
            case "imports": return [.mailboxAccess, .imports]
            case "grants", "vendors", "client-links", "connect", "onboarding", "connect-links", "signin", "oauth-apps":
                return [.mailboxAccess]
            case "domains": return [.emailAccounts, .mailboxAccess, .store]
            default: return [.emailAccounts]
            }
        case "cloud-link", "pool-link", "warmup", "outreach": return [.emailAccounts]
        case "placement", "deliverability":
            return second == "seeds" ? [.placement, .emailAccounts] : [.placement]
        case "analytics": return second == "inbox-tagging" ? [.analytics, .unibox] : [.analytics]
        case "organization": return [.team, .settings]
        case "teams": return [.team]
        case "templates", "email-images": return [.templates]
        case "crm", "deals", "pipelines", "tasks", "task-types": return [.crm]
        case "meetings": return [.meetings]
        case "automations": return [.automations]
        case "integrations", "lead-sync", "webhooks", "webhook", "apollo", "clay", "salesforce", "companyenrich":
            return [.integrations]
        case "api-keys", "oauth": return [.apiKeys]
        case "auth", "me":
            if parts.contains("notifications") { return [.notifications] }
            return [.me]
        case "audit-logs": return [.audit]
        case "subscription": return [.billing]
        case "ai", "mcp", "generation": return [.ai]
        case "forms": return [.forms]
        case "social": return second == "imports" ? [.social, .imports] : [.social]
        case "agency":
            let area = parts.count > 2 ? parts[2] : ""
            switch area {
            case "inbox": return [.agency, .unibox]
            case "mailboxes": return [.agency, .emailAccounts]
            case "store": return [.agency, .store]
            case "vendors": return [.agency, .mailboxAccess]
            case "api-keys": return [.agency, .apiKeys]
            default: return [.agency]
            }
        case "reports": return [.agency]
        case "store": return [.store]
        case "leads": return [.leads]
        case "advisor": return [.advisor]
        case "migrations": return [.settings]
        default: return []
        }
    }
}

/// How well the realtime socket is doing, from the heartbeat roundtrip with the web dashboard's bands.
enum RealtimeConnectionQuality: String, Sendable {
    case good, degraded, poor, connecting, offline
}

// MARK: - Presence

struct PresenceMeta: Identifiable, Sendable {
    var id: String { phxRef ?? UUID().uuidString }
    var phxRef: String?
    var name: String?
    var avatar: String?
    var page: String?
    var resource: String?
    var action: String?
    var onlineAt: Double?
    var updatedAt: Double?

    static func parse(_ dict: [String: Any]) -> PresenceMeta {
        PresenceMeta(
            phxRef: dict["phx_ref"] as? String,
            name: dict["name"] as? String,
            avatar: dict["avatar"] as? String,
            page: dict["page"] as? String,
            resource: dict["resource"] as? String,
            action: dict["action"] as? String,
            onlineAt: dict["online_at"] as? Double,
            updatedAt: dict["updated_at"] as? Double
        )
    }
}

struct PresenceMember: Identifiable, Sendable {
    var id: String
    var metas: [PresenceMeta]

    /// The most informative meta (an active editing/replying one wins).
    var primary: PresenceMeta? {
        metas.first { $0.action == "editing" || $0.action == "replying" } ?? metas.first
    }
}

@MainActor
@Observable
final class PresenceStore {
    private(set) var members: [String: [PresenceMeta]] = [:]
    /// Set while policy keeps presence from this member (restricted, or no policy yet); the data still syncs underneath.
    private(set) var hidden = true
    /// Called with members whose last meta left, so their live pointers go at once.
    @ObservationIgnored var onDeparted: ((Set<String>) -> Void)?

    func setHidden(_ value: Bool) { if hidden != value { hidden = value } }

    var online: [PresenceMember] {
        guard !hidden else { return [] }
        return members
            .filter { !$0.value.isEmpty }
            .map { PresenceMember(id: $0.key, metas: $0.value) }
            .sorted { ($0.primary?.name ?? $0.id) < ($1.primary?.name ?? $1.id) }
    }

    var onlineCount: Int { hidden ? 0 : members.values.filter { !$0.isEmpty }.count }

    /// A member's identity as presence carries it, for labelling their live pointer; nil when not online.
    func identity(of userID: String) -> PresenceMeta? {
        guard !hidden, let metas = members[userID], !metas.isEmpty else { return nil }
        return metas.max { ($0.updatedAt ?? $0.onlineAt ?? 0) < ($1.updatedAt ?? $1.onlineAt ?? 0) }
    }

    /// Members currently on a given resource (excluding a user id, usually self).
    func viewers(of resource: String, excluding userID: String?) -> [PresenceMember] {
        online.compactMap { member in
            guard member.id != userID else { return nil }
            let matching = member.metas.filter { $0.resource == resource }
            guard !matching.isEmpty else { return nil }
            return PresenceMember(id: member.id, metas: matching)
        }
    }

    func applyState(_ payload: [String: Any]) {
        var next: [String: [PresenceMeta]] = [:]
        for (userID, entry) in payload {
            guard let entry = entry as? [String: Any],
                  let metas = entry["metas"] as? [[String: Any]]
            else { continue }
            next[userID] = metas.map(PresenceMeta.parse)
        }
        let gone = Set(members.keys).subtracting(next.keys)
        members = next
        if !gone.isEmpty { onDeparted?(gone) }
    }

    func applyDiff(_ payload: [String: Any]) {
        var next = members
        if let leaves = payload["leaves"] as? [String: Any] {
            for (userID, entry) in leaves {
                guard let entry = entry as? [String: Any],
                      let metas = entry["metas"] as? [[String: Any]]
                else { continue }
                let leftRefs = Set(metas.compactMap { $0["phx_ref"] as? String })
                next[userID] = (next[userID] ?? []).filter { meta in
                    guard let ref = meta.phxRef else { return false }
                    return !leftRefs.contains(ref)
                }
                if next[userID]?.isEmpty == true { next.removeValue(forKey: userID) }
            }
        }
        if let joins = payload["joins"] as? [String: Any] {
            for (userID, entry) in joins {
                guard let entry = entry as? [String: Any],
                      let metas = entry["metas"] as? [[String: Any]]
                else { continue }
                let incoming = metas.map(PresenceMeta.parse)
                let incomingRefs = Set(incoming.compactMap(\.phxRef))
                var kept = (next[userID] ?? []).filter { meta in
                    guard let ref = meta.phxRef else { return false }
                    return !incomingRefs.contains(ref)
                }
                kept.append(contentsOf: incoming)
                next[userID] = kept
            }
        }
        let gone = Set(members.keys).subtracting(next.keys)
        members = next
        if !gone.isEmpty { onDeparted?(gone) }
    }

    func reset() { members = [:] }
}

/// The org stream's resume position, bound to the org it was read in (read from socket threads).
private final class ResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var org: String?
    private var seq: Int?

    func reset(org: String?) {
        lock.lock(); self.org = org; seq = nil; lock.unlock()
    }

    /// The last seq seen on `org`'s stream, or nil when none was or the org changed.
    func seq(for org: String?) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return org != nil && org == self.org ? seq : nil
    }

    /// Records `seq` for `org` only; a value for any other org changes nothing.
    func set(_ value: Int, for org: String) {
        lock.lock(); if self.org == org { seq = value }; lock.unlock()
    }

    /// The resume payload for joining `topic`, which only `org:<org>` carries.
    func joinPayload(for topic: String) -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        guard let org, topic == "org:\(org)", let seq else { return [:] }
        return ["resume": ["last_seq": seq]]
    }
}

/// A frame handed from a socket thread to the main actor; the payload is only read there.
private struct InboundFrame: @unchecked Sendable {
    let topic: String
    let event: String
    let payload: [String: Any]
    let connection: Int
}

// MARK: - Realtime service

@MainActor
@Observable
final class RealtimeService {
    enum ConnectionState { case disconnected, connecting, connected }

    let presence = PresenceStore()
    /// Ephemeral pointers, selections, node moves and patches for shared surfaces.
    let live = LiveStore()
    private(set) var connectionState: ConnectionState = .disconnected
    private(set) var pulses: [RealtimeDomain: Int] = [:]
    /// Last heartbeat roundtrip in milliseconds; nil until one is answered on the current socket.
    private(set) var latencyMs: Int?
    /// Socket drops since it was last up; above zero the quality reads connecting rather than offline.
    private(set) var reconnectAttempt = 0

    /// Connection quality for collaboration status UI, with the web dashboard's bands (500 ms, 2 s).
    var connectionQuality: RealtimeConnectionQuality {
        switch connectionState {
        case .disconnected: return userID == nil ? .offline : (reconnectAttempt > 0 ? .connecting : .offline)
        case .connecting: return .connecting
        case .connected:
            guard let latencyMs else { return .good }
            if latencyMs > 2000 { return .poor }
            if latencyMs > 500 { return .degraded }
            return .good
        }
    }

    private let api: APIClient
    private let socket = PhoenixSocket()
    private let log = Logger(subsystem: "com.warmbly.app", category: "realtime")

    private var userID: String?
    private var orgID: String?
    private let resume = ResumeBox()
    /// Frames from a socket connection at or below this were opened for an earlier scope.
    @ObservationIgnored private var retiredConnection = 0
    /// Bumped on every scope change, so a coalesced flush or catch-up queued for the old one does nothing.
    @ObservationIgnored private var scopeEpoch = 0

    @ObservationIgnored private var hadConnection = false
    @ObservationIgnored private var disconnectedAt: Date?
    @ObservationIgnored private var awaitingResume = false
    @ObservationIgnored private var lastCatchUp = Date.distantPast
    @ObservationIgnored private var catchUpTask: Task<Void, Never>?
    @ObservationIgnored private var resumeTimeout: Task<Void, Never>?

    @ObservationIgnored private var pendingFast: Set<RealtimeDomain> = []
    @ObservationIgnored private var fastStarted: Date?
    @ObservationIgnored private var fastTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSlow: Set<RealtimeDomain> = []
    @ObservationIgnored private var slowTask: Task<Void, Never>?

    /// What was last pushed (or would be), after policy.
    private var currentPresence: (page: String?, resource: String?, action: String?) = (nil, nil, nil)
    /// The record the member has open on this device, whatever is shared; Remie reads it.
    private(set) var focusedResource: String?
    /// The topmost screen's claim wins; a released claim hands presence back to the screen beneath it.
    @ObservationIgnored private var claims: [(token: UUID, resource: String?, action: String, orgID: String?)] = []
    /// The page path the shell reports when the top claim names no page, with the workspace it was reported in.
    @ObservationIgnored private var shellPage: (path: String?, orgID: String?) = (nil, nil)
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var lastPushed: [String: String]?
    @ObservationIgnored private var presenceTrailing: Task<Void, Never>?
    private var lastPresencePush = Date.distantPast
    /// Set by the shell for the member and workspace on screen; ignored when it names another.
    private(set) var policy: CollaborationPolicy?

    /// The policy in force for the open scope; nil while none matches it.
    var effectivePolicy: CollaborationPolicy? {
        guard let policy, policy.userID == userID, policy.orgID == orgID else { return nil }
        return policy
    }

    /// The dashboard page this member is on (the record's page first), as presence shares it.
    var currentPage: String? { currentPresence.page }

    /// Surfaces with their own pointer layer (canvases, full-screen editors) silence the page layer while shown.
    private(set) var livePageSuppressors: Set<UUID> = []
    func suppressLivePage(_ token: UUID, _ active: Bool) {
        if active { livePageSuppressors.insert(token) } else { livePageSuppressors.remove(token) }
    }

    /// Whether live frames may leave this device now.
    var canSendLive: Bool {
        connectionState == .connected && foreground && effectivePolicy?.activity == true
    }

    /// Coalescing windows: a burst shares one bump, a steady stream bumps at most once a second.
    private static let fastDelay: TimeInterval = 0.3
    private static let fastMaxWait: TimeInterval = 1.0
    /// Warmup traffic arrives all day across a pool; its views refresh at most this often.
    private static let slowDelay: TimeInterval = 15
    /// Catch-up after a reconnect: only after a real outage, and at most once per window.
    private static let catchUpGap: TimeInterval = 5
    private static let catchUpWindow: TimeInterval = 30

    init(api: APIClient) {
        self.api = api

        socket.urlProvider = { [api] in
            guard let bootstrap: GetSocket = try? await api.post("getaway"),
                  var components = URLComponents(string: bootstrap.url)
            else { return nil }
            var items = components.queryItems ?? []
            if !items.contains(where: { $0.name == "vsn" }) {
                items.append(URLQueryItem(name: "vsn", value: "1.0.0"))
            }
            components.queryItems = items
            // Advanced override: swap only the origin, keeping the signed
            // path/token the backend minted.
            let override = AppConfig.realtimeOriginOverride.trimmingCharacters(in: .whitespaces)
            if !override.isEmpty, let originURL = URL(string: override), let host = originURL.host {
                components.host = host
                components.port = originURL.port
                if let scheme = originURL.scheme {
                    components.scheme = scheme == "https" ? "wss" : scheme == "http" ? "ws" : scheme
                }
            }
            return components.url
        }
        socket.joinPayloadProvider = { [resume] topic in
            // Runs on socket threads; only touch the lock-protected resume box.
            resume.joinPayload(for: topic)
        }
        // Main-queue hops keep socket callbacks in arrival order, which seq handling relies on.
        socket.onState = { [weak self] state in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handleSocketState(state) } }
        }
        socket.onEvent = { [weak self] message in
            let frame = InboundFrame(topic: message.topic, event: message.event, payload: message.payload, connection: message.connection)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(frame) } }
        }
        socket.onJoin = { [weak self] topic, ok, response, connection in
            let frame = InboundFrame(topic: topic, event: ok ? "ok" : "error", payload: response, connection: connection)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handleJoin(frame) } }
        }
        socket.onLatency = { [weak self] value in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.latencyMs = value } }
        }
        live.canSendProvider = { [weak self] in self?.canSendLive ?? false }
        live.chatSurfacesProvider = { [weak self] in
            guard let policy = self?.effectivePolicy, policy.activity else { return nil }
            return policy.chatSurfaces
        }
        live.transport = { [weak self] kind, payload in
            guard let self, self.canSendLive, let orgID = self.orgID, self.socket.holds("org:\(orgID)") else { return false }
            self.socket.push(topic: "org:\(orgID)", event: "live:\(kind)", payload: payload)
            return true
        }
        presence.onDeparted = { [weak self] users in
            users.forEach { self?.live.forget($0) }
        }
    }

    // MARK: Lifecycle

    /// Idempotent for the same member and workspace; another member reconnects from scratch, another workspace swaps the org topic.
    func connect(userID: String, orgID: String) {
        if let current = self.userID, current != userID { disconnect() }
        if self.userID == userID, self.orgID == orgID {
            socket.connect()
            return
        }
        if let previous = self.orgID {
            socket.leave("org:\(previous)")
            resetScope()
        }
        self.userID = userID
        self.orgID = orgID
        presence.setHidden(effectivePolicy?.presence != true)
        recomputePresence()
        resume.reset(org: orgID)
        socket.join("user:\(userID)")
        socket.join("org:\(orgID)")
        socket.connect()
    }

    /// Foreground kick: recheck the socket immediately instead of letting the
    /// heartbeat watchdog discover a suspension-killed connection ~30s late.
    func nudge() {
        guard userID != nil else { return }
        socket.nudge()
    }

    func disconnect() {
        socket.disconnect()
        retiredConnection = socket.connection
        resetScope()
        userID = nil
        orgID = nil
        policy = nil
        presence.setHidden(true)
        resume.reset(org: nil)
        hadConnection = false
        disconnectedAt = nil
        lastCatchUp = .distantPast
        connectionState = .disconnected
        latencyMs = nil
        reconnectAttempt = 0
    }

    /// Everything bound to the member and workspace on screen goes: presence, queued bumps, a pending catch-up.
    private func resetScope() {
        scopeEpoch += 1
        presence.reset()
        live.reset()
        currentPresence = (nil, nil, nil)
        lastPushed = nil
        presenceTrailing?.cancel()
        presenceTrailing = nil
        lastPresencePush = .distantPast
        pendingFast = []
        pendingSlow = []
        fastStarted = nil
        fastTask?.cancel()
        fastTask = nil
        slowTask?.cancel()
        slowTask = nil
        catchUpTask?.cancel()
        catchUpTask = nil
        resumeTimeout?.cancel()
        resumeTimeout = nil
        awaitingResume = false
    }

    private func handleSocketState(_ state: PhoenixSocket.State) {
        guard userID != nil else {
            connectionState = .disconnected
            return
        }
        switch state {
        case .disconnected:
            if connectionState != .disconnected, hadConnection { reconnectAttempt += 1 }
            connectionState = .disconnected
            latencyMs = nil
            // Live frames are never replayed, so what was shown from the dropped socket goes.
            live.reset()
            lastPushed = nil
            if hadConnection, disconnectedAt == nil { disconnectedAt = Date() }
        case .connecting:
            connectionState = .connecting
        case .connected:
            connectionState = .connected
            reconnectAttempt = 0
            if hadConnection, let since = disconnectedAt, Date().timeIntervalSince(since) > Self.catchUpGap {
                // A resumable stream replays the org's events; only what rode the user topic needs a refetch.
                if resume.seq(for: orgID) != nil {
                    awaitingResume = true
                    armResumeTimeout()
                } else {
                    catchUp()
                }
            }
            hadConnection = true
            disconnectedAt = nil
        }
    }

    /// When the org join never answers with resumed or resume_failed, the full catch-up runs anyway.
    private func armResumeTimeout() {
        resumeTimeout?.cancel()
        let scope = scopeEpoch
        resumeTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, !Task.isCancelled, scope == self.scopeEpoch, self.awaitingResume else { return }
            self.awaitingResume = false
            self.catchUp()
        }
    }

    private func handleJoin(_ frame: InboundFrame) {
        guard let orgID, frame.topic == "org:\(orgID)", frame.connection > retiredConnection,
              frame.connection == socket.connection else { return }
        if frame.event == "ok" {
            if resume.seq(for: orgID) == nil, let seq = (frame.payload["seq"] as? NSNumber)?.intValue {
                resume.set(seq, for: orgID)
            }
            pushCurrentPresence(force: true)
        } else {
            log.warning("org join refused: \(String(describing: frame.payload["reason"] ?? "unknown"))")
        }
    }

    // MARK: Invalidation

    func pulse(for domain: RealtimeDomain) -> Int {
        pulses[domain] ?? 0
    }

    /// Sum of several domains' pulses, for a view that refreshes when any of them moves.
    func pulse(forAny domains: some Sequence<RealtimeDomain>) -> Int {
        domains.reduce(0) { $0 &+ (pulses[$1] ?? 0) }
    }

    private func bump(_ domains: some Sequence<RealtimeDomain>) {
        for domain in domains {
            pulses[domain] = (pulses[domain] ?? 0) &+ 1
        }
    }

    /// Queues a bump: `slow` ones settle over 15 s, the rest share one bump per short burst.
    private func enqueue(_ domains: [RealtimeDomain], slow: Bool = false) {
        let fresh = Set(domains)
        guard !fresh.isEmpty else { return }
        if slow {
            pendingSlow.formUnion(fresh.subtracting(pendingFast))
            armSlowFlush()
            return
        }
        pendingFast.formUnion(fresh)
        let now = Date()
        let started = fastStarted ?? now
        fastStarted = started
        let wait = max(0, min(Self.fastDelay, Self.fastMaxWait - now.timeIntervalSince(started)))
        fastTask?.cancel()
        let scope = scopeEpoch
        fastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled, scope == self.scopeEpoch else { return }
            self.flushFast()
        }
    }

    private func flushFast() {
        let domains = pendingFast
        pendingFast = []
        fastStarted = nil
        fastTask = nil
        pendingSlow.subtract(domains)
        bump(domains)
    }

    private func armSlowFlush() {
        guard slowTask == nil else { return }
        let scope = scopeEpoch
        slowTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.slowDelay * 1_000_000_000))
            guard let self, !Task.isCancelled, scope == self.scopeEpoch else { return }
            let domains = self.pendingSlow
            self.pendingSlow = []
            self.slowTask = nil
            self.bump(domains)
        }
    }

    /// Refetches every domain once after a real outage; a second one inside the window is folded into one at its end.
    private func catchUp() {
        let elapsed = Date().timeIntervalSince(lastCatchUp)
        guard elapsed < Self.catchUpWindow else {
            runCatchUp()
            return
        }
        guard catchUpTask == nil else { return }
        let scope = scopeEpoch
        let wait = Self.catchUpWindow - elapsed
        catchUpTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled, scope == self.scopeEpoch else { return }
            self.catchUpTask = nil
            self.runCatchUp()
        }
    }

    private func runCatchUp() {
        lastCatchUp = Date()
        pendingFast = []
        pendingSlow = []
        fastStarted = nil
        fastTask?.cancel()
        fastTask = nil
        bump(RealtimeDomain.allCases)
    }

    /// Accepts a frame only for the member, workspace and socket on screen now.
    private func receive(_ frame: InboundFrame) {
        guard let userID, frame.connection > retiredConnection else { return }
        let orgTopic = orgID.map { "org:\($0)" }
        let onOrg = frame.topic == orgTopic
        guard onOrg || frame.topic == "user:\(userID)" else { return }
        let payload = frame.payload

        // The org cursor advances only from the org's own topic; a replayed or doubled seq is ignored.
        if onOrg, let orgID, let seq = (payload["seq"] as? NSNumber)?.intValue {
            if let last = resume.seq(for: orgID), seq <= last { return }
            resume.set(seq, for: orgID)
        }

        switch frame.event {
        case "presence_state":
            guard onOrg else { return }
            presence.applyState(payload)
            lastPushed = nil
            pushCurrentPresence(force: true)
            return
        case "presence_diff":
            guard onOrg else { return }
            presence.applyDiff(payload)
            return
        case "rate_limited":
            return
        case "resumed":
            guard onOrg else { return }
            if awaitingResume {
                awaitingResume = false
                resumeTimeout?.cancel()
                // The org stream was replayed; user-topic notices were not.
                enqueue([.notifications])
            }
            return
        case "resume_failed":
            guard onOrg, let orgID else { return }
            if let seq = (payload["current_seq"] as? NSNumber)?.intValue { resume.set(seq, for: orgID) }
            awaitingResume = false
            resumeTimeout?.cancel()
            catchUp()
            return
        default:
            break
        }

        let name = normalized(frame.event)
        if name.hasPrefix("LIVE_") {
            receiveLive(name, payload, onOrg: onOrg, selfID: userID, connection: frame.connection)
            return
        }
        if name.hasPrefix("PRESENCE") || name == "RATE_LIMITED" { return }
        // The user topic carries every workspace's events for this member; only the open one's, and the personal feed, apply.
        if !name.contains("NOTIFICATION"), let eventOrg = Self.eventOrg(payload), eventOrg != orgID { return }

        if name == "AUDIT_CREATED" {
            var domains: [RealtimeDomain] = [.audit]
            if let entityType = payload["entity_type"] as? String {
                domains += Self.spine[entityType] ?? []
            }
            enqueue(domains)
            return
        }
        let route = Self.route(name, payload)
        enqueue(route.domains, slow: route.slow)
    }

    /// The workspace an event is about, under any of the keys the publisher uses.
    private static func eventOrg(_ payload: [String: Any]) -> String? {
        for key in ["org_id", "organization_id", "authorization_org_id"] {
            if let value = payload[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private func normalized(_ raw: String) -> String {
        raw.uppercased()
            .map { ".:- \t".contains($0) ? "_" : $0 }
            .reduce(into: "") { partial, ch in
                if ch == "_", partial.hasSuffix("_") { return }
                partial.append(ch)
            }
    }

    /// entity_type -> domains, mirroring the web's spine map (useRealtimeEvents.ts).
    private static let spine: [String: [RealtimeDomain]] = [
        "contact": [.contacts],
        "campaign": [.campaigns, .analytics],
        "campaign_lead": [.contacts, .campaigns],
        "step": [.campaigns],
        "segment": [.contacts, .campaigns],
        "suppression": [.contacts, .analytics],
        "form": [.forms],
        "client_report": [.agency],
        "agency": [.agency, .team],
        "workspace_brand": [.agency, .settings],
        "email_account": [.emailAccounts, .analytics, .mailboxAccess, .placement],
        "mailbox_import": [.mailboxAccess, .imports],
        "client_connect_link": [.mailboxAccess],
        "mailbox_grant": [.mailboxAccess, .emailAccounts],
        "mailbox_vendor": [.mailboxAccess],
        "mailbox_oauth_app": [.mailboxAccess],
        "mailbox_connect_link": [.mailboxAccess],
        "domain_redirect": [.mailboxAccess],
        "store_order": [.store],
        "store_domain": [.store, .mailboxAccess],
        "store_mailbox": [.store, .emailAccounts],
        "social_account": [.social],
        "social_link": [.social],
        "linkedin_saved_search": [.social],
        "api_key": [.apiKeys],
        "oauth_application": [.apiKeys],
        "app_listing": [.apiKeys, .integrations],
        "oauth_authorization": [.apiKeys, .settings, .integrations],
        "oauth_developer_block": [.apiKeys],
        "webhook": [.settings, .integrations],
        "template": [.templates],
        "email_image": [.templates],
        "organization": [.team, .settings],
        "org_risk": [.settings, .emailAccounts, .analytics],
        "organization_member": [.team],
        "invitation": [.team],
        "team": [.team],
        "role": [.team],
        "user": [.me, .team],
        "automation": [.automations],
        "integration": [.integrations, .crm],
        "lead_sync_source": [.integrations, .contacts],
        "lead": [.leads],
        "lead_search": [.leads],
        "meeting": [.meetings, .crm],
        "subscription": [.billing],
        "referral_credit": [.billing],
        "credit_purchase": [.billing],
        "credit_grant": [.billing],
        "advisor_finding": [.advisor],
        "settings": [.settings],
        "org_archive": [.settings],
        "tool_migration": [.settings, .campaigns, .contacts, .emailAccounts],
        "unibox": [.unibox],
        "crm_note": [.crm, .contacts],
        "crm_pipeline": [.crm],
        "crm_stage": [.crm],
        "crm_deal": [.crm, .contacts],
        "crm_task": [.crm],
        "warmup_routing_rule": [.emailAccounts, .analytics],
        "placement_test": [.placement],
        "placement_monitor": [.placement],
        "placement_batch": [.placement],
        "cloud_link": [.emailAccounts],
        "pool_link": [.emailAccounts],
        "folder": [.me, .campaigns],
        "tag": [.me, .emailAccounts, .unibox],
        "category": [.me, .contacts],
        "ai_session": [.ai],
        "ai_skill": [.ai],
        "ai_tool_policy": [.ai],
        "mcp_server": [.ai],
    ]

    /// Event name -> domains, in the web dashboard's order so the more specific families win.
    private static func route(_ name: String, _ payload: [String: Any]) -> (domains: [RealtimeDomain], slow: Bool) {
        func has(_ needles: String...) -> Bool { needles.contains { name.contains($0) } }
        if name.contains("NOTIFICATION") { return ([.notifications], false) }
        if name == "PLACEMENT_TEST_UPDATED" { return ([.placement, .analytics], false) }
        if name.hasPrefix("SOCIAL_") {
            if name == "SOCIAL_MESSAGE" { return ([.social, .unibox], false) }
            if name == "SOCIAL_IMPORT_UPDATED" { return ([.social, .imports], false) }
            if name == "SOCIAL_ACTION_UPDATED" { return ([.social, .campaigns], false) }
            return ([.social], false)
        }
        if name.hasPrefix("STORE_") {
            if name == "STORE_ORDER_UPDATED" { return ([.store], false) }
            if name == "STORE_DOMAIN_UPDATED" { return ([.store, .mailboxAccess], false) }
            return ([.store, .emailAccounts], false)
        }
        if name == "MAILBOX_IMPORT_PROGRESS" { return ([.mailboxAccess, .imports, .emailAccounts], false) }
        if name == "CRM_SYNCED" { return ([.crm, .contacts], false) }
        if name == "CONTACT_IMPORT_PROGRESS" {
            // The import's own row moves every beat; the lists it fills only once it settles.
            let status = payload["status"] as? String ?? ""
            let settled = ["completed", "cancelled", "failed"].contains(status)
            return (settled ? [.imports, .contacts, .campaigns, .billing] : [.imports], false)
        }
        if has("AI_DRAFT") { return ([.unibox], false) }
        if has("EMAIL_RECEIVED", "NEW_EMAIL", "INBOX_NEW") { return ([.unibox, .analytics, .emailAccounts], false) }
        if has("EMAIL_UPDATED", "EMAIL_DELETED", "INBOX_UPDATE") { return ([.unibox, .analytics, .notifications], false) }
        if has("CREDITS") { return ([.billing], false) }
        if has("FORM_SUBMISSION") { return ([.forms, .contacts], false) }
        if has("AI_RESEARCH", "RESEARCH_PROGRESS") { return ([.research, .contacts], false) }
        if has("CONTACT") { return ([.contacts, .campaigns, .analytics], false) }
        if name == "PAGE_HIT" { return ([.contacts], false) }
        if name.hasPrefix("DIRECT_EMAIL_") { return ([.analytics], false) }
        if has("EMAIL_REPLIED") { return ([.campaigns, .analytics, .unibox, .contacts, .crm], false) }
        if has("EMAIL_BOUNCED") { return ([.campaigns, .analytics, .contacts], false) }
        if has("CAMPAIGN", "EMAIL_SENT", "EMAIL_OPENED", "EMAIL_CLICKED", "TASK_PROGRESS", "EMAIL_FAILED") {
            return ([.campaigns, .analytics], false)
        }
        if name.hasPrefix("ANALYTICS_") { return ([.analytics], false) }
        if name == "ERROR" { return ([.emailAccounts, .unibox], false) }
        if name == "WARMUP_PLACEMENT" || name == "WARMUP_ACTIVITY" { return ([.analytics, .emailAccounts], true) }
        if has("ACCOUNT", "EMAIL_STATUS", "EMAIL_ERROR", "WARMUP") { return ([.emailAccounts, .analytics], false) }
        if has("BULK") { return ([.contacts], false) }
        if has("MEETING", "BOOKING") { return ([.meetings, .crm], false) }
        if has("DEAL") { return ([.crm, .contacts], false) }
        if has("PIPELINE", "STAGE", "CRM_TASK") { return ([.crm], false) }
        // System-created CRM tasks and deals publish nothing of their own, so a campaign task pulse refreshes them.
        if name.hasPrefix("TASK_") { return ([.campaigns, .crm], false) }
        if has("SUBSCRIPTION", "PLAN", "BILLING", "LIMIT") { return ([.billing, .me], false) }
        if has("MEMBER", "INVITATION", "ORGANIZATION", "SETTINGS") { return ([.team, .settings], false) }
        if has("API_KEY") { return ([.apiKeys], false) }
        if has("AUTOMATION") { return ([.automations], false) }
        if has("INTEGRATION", "CONNECTION") { return ([.integrations], false) }
        if has("TEMPLATE") { return ([.templates], false) }
        if has("WEBHOOK") { return ([.integrations, .settings], false) }
        if has("DANGER", "DELETION") { return ([.me, .settings], false) }
        return ([], false)
    }

    // MARK: Presence pushes

    /// Applies a vetted live frame only on the open org's own topic and workspace, from another member, when activity is allowed.
    private func receiveLive(_ name: String, _ payload: [String: Any], onOrg: Bool, selfID: String, connection: Int) {
        guard onOrg, connection == socket.connection, foreground, let orgID, let policy = effectivePolicy, policy.activity,
              Self.eventOrg(payload) == orgID,
              let sender = payload["user_id"] as? String, !sender.isEmpty, sender != selfID
        else { return }
        live.receive(event: name, userID: sender, payload: payload, chatSurfaces: policy.chatSurfaces)
    }

    // MARK: Collaboration policy

    /// The shell states what this member may share and see; anything for another member or workspace is ignored.
    func applyCollaborationPolicy(_ next: CollaborationPolicy?) {
        guard next != policy else { return }
        let hadActivity = effectivePolicy?.activity == true
        let hadSurfaces = effectivePolicy?.chatSurfaces
        policy = next
        let current = effectivePolicy
        presence.setHidden(current?.presence != true)
        if hadActivity, current?.activity != true {
            live.reset()
        } else if let current, current.activity, let hadSurfaces, !hadSurfaces.subtracting(current.chatSurfaces).isEmpty {
            live.dropChat(outside: current.chatSurfaces)
        }
        pushCurrentPresence(force: true)
    }

    /// The app left or returned to the foreground; in the background nothing live is shown or sent.
    func setForeground(_ active: Bool) {
        guard foreground != active else { return }
        if !active {
            // Gone frames leave while still allowed; then nothing more is shown or sent.
            live.suspend()
            foreground = false
            pushCurrentPresence(force: true)
            return
        }
        foreground = true
        pushCurrentPresence(force: true)
    }

    // MARK: Presence pushes

    /// The page the shell has open, as a dashboard path (`/app/...`).
    func setPage(_ page: String?, orgID: String?) {
        guard shellPage.path != page || shellPage.orgID != orgID else { return }
        shellPage = (page, orgID)
        recomputePresence()
    }

    /// A screen claims a record (nil for one with none yet) in `orgID`; the most recent claim still on screen is shared.
    func claimPresence(_ token: UUID, resource: String?, action: String, orgID: String?) {
        if let index = claims.firstIndex(where: { $0.token == token }) {
            claims[index] = (token, resource, action, orgID)
        } else {
            claims.append((token, resource, action, orgID))
        }
        recomputePresence()
    }

    func releasePresence(_ token: UUID) {
        let before = claims.count
        claims.removeAll { $0.token == token }
        if claims.count != before { recomputePresence() }
    }

    /// Kept for screens that set presence directly: one shared claim, released by a nil resource.
    func setPresence(page: String?, resource: String?, action: String?) {
        if let resource {
            claimPresence(Self.legacyClaim, resource: resource, action: action ?? "viewing", orgID: orgID)
        } else {
            releasePresence(Self.legacyClaim)
        }
    }

    private static let legacyClaim = UUID()

    /// Only claims made in the open workspace count, so a screen of the one just left never speaks for this one.
    private func recomputePresence() {
        let top = claims.last { $0.orgID == orgID }
        focusedResource = top?.resource
        let page = top?.resource.flatMap(PresenceKey.page(for:)) ?? (shellPage.orgID == orgID ? shellPage.path : nil)
        let next: (page: String?, resource: String?, action: String?) = (page, top?.resource, top?.resource == nil ? nil : top?.action)
        guard next != currentPresence else { return }
        currentPresence = next
        pushCurrentPresence(force: false)
    }

    /// Throttled to the 60/min ws_event budget with a trailing push, so the last change always lands.
    private func pushCurrentPresence(force: Bool) {
        guard connectionState == .connected, let orgID, let policy = effectivePolicy, policy.presence else { return }
        let sharing = policy.activity && foreground
        let shared: [String: String] = sharing ? [
            "page": currentPresence.page ?? "",
            "resource": currentPresence.resource ?? "",
            "action": currentPresence.action ?? "",
        ] : ["page": "", "resource": "", "action": foreground ? "" : "idle"]
        if !force, shared == lastPushed { return }
        let wait = 1.5 - Date().timeIntervalSince(lastPresencePush)
        if !force, wait > 0 {
            guard presenceTrailing == nil else { return }
            let scope = scopeEpoch
            presenceTrailing = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard let self, !Task.isCancelled, scope == self.scopeEpoch else { return }
                self.presenceTrailing = nil
                self.pushCurrentPresence(force: false)
            }
            return
        }
        presenceTrailing?.cancel()
        presenceTrailing = nil
        lastPresencePush = Date()
        lastPushed = shared
        var payload: [String: Any] = [:]
        for (key, value) in shared { payload[key] = value.isEmpty ? NSNull() : value }
        socket.push(topic: "org:\(orgID)", event: "presence:update", payload: payload)
    }
}

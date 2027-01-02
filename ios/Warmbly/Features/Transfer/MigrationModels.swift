import SwiftUI

/// Whose migrations a call reaches: the current workspace, or one agency.
struct MigrationScope: Hashable, Sendable {
    let agencyID: String?

    var isAgency: Bool { agencyID != nil }

    /// Raw segments: the client percent-encodes each one as it builds the URL.
    var base: String {
        guard let agencyID else { return "migrations" }
        return "agency/\(agencyID)/migrations"
    }

    func path(_ id: String, _ action: String? = nil) -> String {
        return [base, id, action].compactMap { $0 }.joined(separator: "/")
    }
}

/// Kinds in the order a migration applies them.
enum MigrationKind: String, CaseIterable, Identifiable {
    case blocklist, mailboxes, campaigns, leads

    var id: String { rawValue }

    var label: String {
        switch self {
        case .blocklist: "Blocklist"
        case .mailboxes: "Mailboxes"
        case .campaigns: "Campaigns"
        case .leads: "Leads"
        }
    }

    func hint(_ provider: WorkspaceDocument) -> String {
        switch self {
        case .blocklist:
            "Blocked addresses and domains join your suppression list first, so nobody who opted out is enrolled."
        case .mailboxes:
            provider.flag("mailbox_secrets")
                ? "SMTP and IMAP mailboxes connect with their saved passwords. Google and Microsoft ones need signing in again."
                : "Listed for reconnecting. Each owner signs in again here, or you send them a connect link."
        case .campaigns:
            "Steps, A/B variants, schedule and settings, created as drafts."
        case .leads:
            "Contacts with their custom fields, enrolled by where they stand in each campaign."
        }
    }
}

enum MigrationStatus {
    static func label(_ status: String) -> String {
        switch status {
        case "scanning": "Scanning"
        case "ready": "Ready to start"
        case "running": "Running"
        case "completed": "Completed"
        case "failed": "Failed"
        case "canceled": "Canceled"
        case "pending": "Waiting"
        default: status.workspaceLabel
        }
    }

    static func active(_ status: String) -> Bool { status == "scanning" || status == "running" }

    /// Past its preview: started, or ended after starting.
    static func started(_ m: WorkspaceDocument) -> Bool {
        let status = m.text("status")
        return ["running", "completed", "canceled"].contains(status) || (status == "failed" && !m.rows("targets").isEmpty)
    }
}

extension Dictionary where Key == String, Value == WorkspaceValue {
    /// One source workspace's stable key: which pasted key read it, and its id there.
    var migrationWorkspaceKey: String { "\(int("key", 0)):\(text("id"))" }

    var migrationSummaries: [WorkspaceDocument] {
        rows("inventory").flatMap { $0.object("inventory").rows("campaign_summaries") }
    }

    /// Counts added across every target.
    func migrationCount(_ key: String) -> Int {
        rows("targets").reduce(0) { $0 + $1.object("counts").int(key) }
    }

    var migrationCountsSummary: String {
        var parts: [String] = []
        let campaigns = migrationCount("campaigns_created")
        let contacts = migrationCount("contacts_imported") + migrationCount("contacts_updated")
        let mailboxes = migrationCount("mailboxes_queued") + migrationCount("mailboxes_manual")
        let blocked = migrationCount("blocklist_imported")
        if campaigns > 0 { parts.append(MigrationText.plural(campaigns, "campaign")) }
        if contacts > 0 { parts.append(MigrationText.plural(contacts, "contact")) }
        if mailboxes > 0 { parts.append(MigrationText.plural(mailboxes, "mailbox", "mailboxes")) }
        if blocked > 0 { parts.append("\(blocked.formatted()) blocked") }
        return parts.joined(separator: ", ")
    }

    var migrationMissingSenders: [WorkspaceDocument] {
        rows("targets").flatMap { $0.object("followup").rows("campaigns") }.filter { !$0.strings("missing_senders").isEmpty }
    }

    var migrationFollowups: Int {
        rows("targets").reduce(0) { $0 + $1.object("followup").rows("reconnect").count } + migrationMissingSenders.count
    }
}

enum MigrationText {
    static func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String {
        "\(n.formatted()) \(n == 1 ? one : (many ?? one + "s"))"
    }

    /// A count the source could not give cheaply is -1.
    static func count(_ raw: String) -> String {
        guard let n = Int(raw), n >= 0 else { return "?" }
        return n.formatted()
    }

    static func source(_ name: String, _ fallback: String) -> String {
        let trimmed = name.trimmedField
        return trimmed.isEmpty ? fallback : trimmed
    }

    static func finished(_ status: String) -> Bool { status == "completed" || status == "archived" }
}

/// What the preview holds until the migration starts, and how it becomes the request.
struct MigrationChoices: Equatable {
    var kinds: [MigrationKind]
    /// Campaign ids left out; every other campaign comes over.
    var excluded: Set<String> = []
    var inFlight = "skip"
    var skipFinished = true
    var warmup = true

    init(provider: WorkspaceDocument) {
        let supported = Set(provider.strings("kinds"))
        kinds = MigrationKind.allCases.filter { supported.contains($0.rawValue) }
    }

    func has(_ kind: MigrationKind) -> Bool { kinds.contains(kind) }

    /// Leads come over with their campaigns, so they cannot be picked alone.
    mutating func set(_ kind: MigrationKind, _ on: Bool) {
        var next = Set(kinds)
        if on { next.insert(kind) } else { next.remove(kind) }
        if kind == .campaigns, !on { next.remove(.leads) }
        kinds = MigrationKind.allCases.filter { next.contains($0) }
    }

    func chosenCampaigns(_ m: WorkspaceDocument) -> [String] {
        m.migrationSummaries
            .filter { !excluded.contains($0.text("id")) && !(skipFinished && MigrationText.finished($0.text("status"))) }
            .map { $0.text("id") }
    }

    func issue(_ m: WorkspaceDocument) -> String? {
        if kinds.isEmpty { return "Choose at least one thing to bring over." }
        if has(.campaigns), !m.migrationSummaries.isEmpty, chosenCampaigns(m).isEmpty {
            return "No campaign is left to bring over. Pick one, or turn campaigns off."
        }
        return nil
    }

    func options(_ m: WorkspaceDocument) -> WorkspaceDocument {
        var out: WorkspaceDocument = [
            "kinds": .strings(kinds.map(\.rawValue)),
            "in_flight": .string(inFlight),
            "skip_finished": .bool(skipFinished),
            "warmup": .bool(warmup),
        ]
        // Nothing left out sends no list, which brings every campaign, including any the preview could not list.
        let ids = has(.campaigns) && !excluded.isEmpty ? chosenCampaigns(m) : []
        if !ids.isEmpty { out["campaign_ids"] = .strings(ids) }
        return out
    }
}

/// Where one source workspace lands in an agency migration.
enum MigrationDestination: Equatable {
    case new(String)
    case existing(String)
    case skip
}

enum MigrationMapping {
    /// A new client named after each source workspace, or the existing client already called that.
    static func initial(_ m: WorkspaceDocument, clients: [WorkspaceDocument], fallback: String) -> [String: MigrationDestination] {
        var byName: [String: String] = [:]
        for client in clients { byName[client.text("name").trimmedField.lowercased()] = client.text("organization_id") }
        var out: [String: MigrationDestination] = [:]
        for row in m.rows("inventory") {
            let ws = row.object("workspace")
            let name = MigrationText.source(ws.text("name"), fallback)
            if !row.text("error").isEmpty {
                out[ws.migrationWorkspaceKey] = .skip
            } else if let existing = byName[name.lowercased()], !existing.isEmpty {
                out[ws.migrationWorkspaceKey] = .existing(existing)
            } else {
                out[ws.migrationWorkspaceKey] = .new(name)
            }
        }
        return out
    }

    static func issue(_ m: WorkspaceDocument, _ mapping: [String: MigrationDestination], fallback: String) -> String? {
        let rows = m.rows("inventory").map { ($0.object("workspace"), mapping[$0.object("workspace").migrationWorkspaceKey] ?? .skip) }
        if !rows.contains(where: { $0.1 != .skip }) { return "Choose a client for at least one source workspace." }
        var seen = Set<String>()
        for (ws, destination) in rows {
            guard case .new(let raw) = destination else { continue }
            let name = raw.trimmedField
            if name.isEmpty { return "Name the new client for \(MigrationText.source(ws.text("name"), fallback))." }
            if !seen.insert(name.lowercased()).inserted { return "Two new clients would both be called \(name)." }
        }
        return nil
    }

    static func targets(_ m: WorkspaceDocument, _ mapping: [String: MigrationDestination]) -> [WorkspaceDocument] {
        m.rows("inventory").map { row in
            let ws = row.object("workspace")
            var target: WorkspaceDocument = ["workspace_id": .string(ws.text("id")), "key": .integer(ws.int("key", 0))]
            switch mapping[ws.migrationWorkspaceKey] ?? .skip {
            case .new(let name): target["create_name"] = .string(name.trimmedField)
            case .existing(let org): target["organization_id"] = .string(org)
            case .skip: target["skip"] = .bool(true)
            }
            return target
        }
    }
}

/// The exact choices a start confirmation names, so the member confirms what is sent.
enum MigrationSummary {
    /// `toolmigrate.campaignCap`: the most campaigns one destination workspace receives.
    static let campaignCap = 500

    static func start(_ m: WorkspaceDocument, _ choices: MigrationChoices, mapping: [String: MigrationDestination]?,
                      clients: [WorkspaceDocument], label: String) -> String {
        var parts: [String] = []
        var kinds: [String] = []
        for kind in choices.kinds {
            switch kind {
            case .campaigns:
                let all = m.migrationSummaries.count
                let chosen = choices.chosenCampaigns(m).count
                kinds.append(choices.excluded.isEmpty && !choices.skipFinished
                             ? "every campaign"
                             : "\(MigrationText.plural(chosen, "campaign")) of \(all.formatted())")
            case .leads:
                kinds.append(choices.inFlight == "restart" ? "leads, restarting those part way through" : "leads, without enrolling those part way through")
            default:
                kinds.append(kind.label.lowercased())
            }
        }
        parts.append("Brings " + ListFormatter.localizedString(byJoining: kinds) + " from \(label).")
        if choices.has(.mailboxes) {
            parts.append(choices.warmup ? "Warmup starts on connected mailboxes." : "Warmup stays off on connected mailboxes.")
        }
        if choices.has(.campaigns), choices.chosenCampaigns(m).count > campaignCap {
            parts.append("At most \(campaignCap.formatted()) campaigns come into any one workspace.")
        }
        if let mapping {
            var created: [String] = []
            var existing: [String] = []
            var skipped = 0
            for row in m.rows("inventory") {
                switch mapping[row.object("workspace").migrationWorkspaceKey] ?? .skip {
                case .new(let name): created.append(name.trimmedField)
                case .existing(let org): existing.append(clients.first { $0.agencyOrgID == org }?.text("name", "a client") ?? "a client")
                case .skip: skipped += 1
                }
            }
            if !created.isEmpty {
                parts.append("Creates \(MigrationText.plural(created.count, "new client")) (\(ListFormatter.localizedString(byJoining: created))), each counting toward the agency's client limit.")
            }
            if !existing.isEmpty {
                parts.append("Adds to \(ListFormatter.localizedString(byJoining: existing)).")
            }
            if skipped > 0 { parts.append("Skips \(MigrationText.plural(skipped, "source workspace")).") }
        } else {
            parts.append("Everything lands in this workspace.")
        }
        if choices.has(.mailboxes) { parts.append("Connected mailboxes count toward each workspace's mailbox allowance.") }
        parts.append("Campaigns arrive as drafts.")
        return parts.joined(separator: " ")
    }
}

/// Credentials typed for one provider: one set per pasted key.
enum MigrationCredentials {
    static func empty(_ provider: WorkspaceDocument?) -> [String: String] {
        var out: [String: String] = [:]
        for field in provider?.rows("fields") ?? [] {
            let options = field.strings("options")
            out[field.text("key")] = !options.isEmpty && !field.flag("optional") ? options[0] : ""
        }
        return out
    }

    static func typed(_ sets: [[String: String]], _ provider: WorkspaceDocument?) -> Bool {
        sets.contains { set in
            (provider?.rows("fields") ?? []).contains { field in
                field.strings("options").isEmpty && !(set[field.text("key")] ?? "").trimmedField.isEmpty
            }
        }
    }

    static func issue(_ sets: [[String: String]], _ provider: WorkspaceDocument) -> String? {
        for (index, set) in sets.enumerated() {
            if let missing = provider.rows("fields").first(where: { !$0.flag("optional") && (set[$0.text("key")] ?? "").trimmedField.isEmpty }) {
                let label = missing.text("label", missing.text("key"))
                return sets.count > 1 ? "Fill in \(label) for key \(index + 1)." : "Fill in \(label)."
            }
        }
        return nil
    }

    static func body(_ sets: [[String: String]]) -> WorkspaceValue {
        .array(sets.map { set in
            var out: WorkspaceDocument = [:]
            for (key, value) in set where !value.trimmedField.isEmpty { out[key] = .string(value.trimmedField) }
            return .object(out)
        })
    }
}

/// The member, sign-in, server and scope a migration read or request belongs to; an answer for another is never applied.
struct MigrationContext: Equatable, Sendable {
    var userID: String?
    var identity: Int
    var origin: String
    var agencyID: String?
    /// The open workspace, for a workspace's own migrations only.
    var orgID: String?

    @MainActor static func current(_ session: SessionStore, _ scope: MigrationScope) async -> MigrationContext {
        let userID = session.user?.id
        let origin = AppConfig.serverOrigin
        let org = scope.isAgency ? nil : session.currentOrgID
        let identity = await session.api.identity
        return MigrationContext(userID: userID, identity: identity, origin: origin, agencyID: scope.agencyID, orgID: org)
    }

    /// Whether the session still shows the member, server and workspace this was captured for (the sign-in is checked per request).
    @MainActor func shown(_ session: SessionStore) -> Bool {
        session.phase == .ready && session.user?.id == userID && AppConfig.serverOrigin == origin
            && (agencyID != nil || session.currentOrgID == orgID) && !(agencyID == nil && session.isSwitchingOrganization)
    }

    /// Runs reads and requests bound to this sign-in and, for a workspace, to that workspace.
    @MainActor func bound<T: Sendable>(_ session: SessionStore, _ work: () async throws -> T) async throws -> T {
        guard shown(session) else { throw RequestScopeError.workspaceChanged }
        let owner = agencyID == nil ? session.workspaceOwner : nil
        if agencyID == nil, owner?.orgID != orgID { throw RequestScopeError.workspaceChanged }
        return try await WorkspaceContext.$identity.withValue(identity) {
            guard let owner else { return try await work() }
            return try await WorkspaceContext.$owner.withValue(owner) { try await work() }
        }
    }
}

/// One submission's exact bytes, key and chooser; retries resend them under the same key while it is live.
struct MigrationSubmission: Equatable {
    let path: String
    let body: Data
    let key: String
    let context: MigrationContext
    /// Built right before its first send; `SendAttempt.keyIsLive` decides whether the key still answers for it.
    let first: Date

    init(path: String, body: Data, context: MigrationContext) {
        self.path = path
        self.body = body
        self.key = UUID().uuidString
        self.context = context
        first = Date()
    }

    var live: Bool { SendAttempt.keyIsLive(since: first) }

    func repeats(path: String, body: Data, context: MigrationContext) -> Bool {
        self.path == path && self.body == body && self.context == context
    }
}

/// A request that went out without a definite answer. Until it is resolved, only it may be sent again.
struct MigrationPending: Equatable {
    let submission: MigrationSubmission
    let message: String
    /// The server may still answer for its key; false once it said it can't tell or the reply was unreadable.
    var answerable = true

    /// Sending it again unchanged can still return the first attempt's answer.
    var resendable: Bool { answerable && submission.live }

    /// What the screen says about sending it again.
    var retryNote: String {
        if resendable {
            return "Sending it again unchanged asks Warmbly for the first attempt's answer instead of making another. Changing anything makes it a new request."
        }
        return submission.live
            ? "Warmbly can't tell how the first attempt ended, so it isn't sent again. Check first, and send a new request only if it didn't go through."
            : "The first attempt was too long ago for Warmbly to ask how it ended. Check first, and send a new request only if it didn't go through."
    }

    /// Reused only while it repeats `path`, `body` and `context` and can still be answered for.
    func reuse(path: String, body: Data, context: MigrationContext, changed: String, check: String) throws -> MigrationSubmission {
        guard submission.repeats(path: path, body: body, context: context) else { throw WorkspaceIssue(changed) }
        guard resendable else { throw WorkspaceIssue(retryNote + " " + check) }
        return submission
    }
}

/// How a failed migration request ended, read through `SendAttempt.classify` and the server's key handling.
enum MigrationOutcome: Equatable {
    /// The server answered for this key and did nothing: a new key is safe.
    case refused
    /// Refused before the key was read (sign-in, role, rate, not sent from this device): nothing ran now, and an earlier uncertainty stays.
    case held
    /// No answer, or still processing: the same request may be asked again for the first answer.
    case askAgain
    /// It may have happened and asking again can't tell: check first.
    case unknown

    var mayHaveHappened: Bool { self == .askAgain || self == .unknown }
}

/// Sends migration requests with stable bytes and sorts what each failure means for its key.
enum MigrationRequest {
    /// Sorted keys, so the same choices always hash to the same request (`middleware/idempotency.go`).
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    static func encode(_ body: WorkspaceDocument) throws -> Data { try encoder.encode(body) }

    static let unreadable = WorkspaceIssue("The server's answer couldn't be read, so Warmbly can't tell whether this went through.")

    /// The key is past `SendAttempt.keyLifetime`; nothing was sent, and an earlier attempt can no longer be asked about.
    struct KeyLapsed: LocalizedError {
        var errorDescription: String? { "This request is too old to resend under its key. Check whether it went through before sending a new one." }
    }

    static func outcome(_ error: Error) -> MigrationOutcome {
        // A success this build can't read may already have done the work.
        if let issue = error as? WorkspaceIssue, issue.message == unreadable.message { return .unknown }
        if error is KeyLapsed { return .unknown }
        switch SendAttempt.classify(error) {
        case .notSent: return answersForKey(error) ? .refused : .held
        case .retrySafe, .processing: return .askAgain
        case .unknown: return .unknown
        }
    }

    /// Sign-in, role and rate refusals free the key without running anything (middleware `classifyOutcome`).
    private static func answersForKey(_ error: Error) -> Bool {
        guard let api = error as? APIError, case let .server(status, _) = api else { return false }
        return status != 401 && status != 403 && status != 428 && status != 429
    }

    static func needsReauth(_ error: Error) -> Bool { (error as? APIError)?.code == "reauth_required" }

    /// Posts the submission under its key, refusing a lapsed key; a 2xx without the expected record counts as no answer.
    static func send(_ api: APIClient, _ submission: MigrationSubmission,
                     accept: @Sendable (WorkspaceDocument) -> Bool = { !$0.recordID.isEmpty }) async throws -> WorkspaceDocument {
        guard submission.live else { throw KeyLapsed() }
        let value: WorkspaceValue = try await api.request(.post, submission.path, bodyData: submission.body,
                                                          idempotencyKey: submission.key)
        let record = value.record
        guard accept(record) else { throw unreadable }
        return record
    }
}

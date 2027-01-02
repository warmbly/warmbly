import SwiftUI

// MARK: - Providers

/// The recipient and sending providers a rule can name: three families, and the single providers in them.
/// Mirrors `web/src/lib/espRules.ts` and the server's `internal/pkg/mailhost`.
enum CampaignProvider {
    static let families = ["google", "microsoft", "other"]
    static let hosts = [
        "google_workspace", "gmail", "microsoft365", "outlook", "zoho", "yahoo", "aol", "icloud", "fastmail", "godaddy",
        "namecheap", "ionos", "hostinger", "ovh", "migadu", "purelymail", "rackspace", "yandex", "gmx", "proton",
    ]

    static func isFamily(_ key: String) -> Bool { families.contains(key) }

    static func label(_ key: String) -> String {
        switch key {
        case "google": "Google"
        case "microsoft": "Microsoft"
        case "other": "Other providers"
        default: hosts.contains(key) ? MailboxBrand(provider: nil, mailHost: key).label : key.workspaceLabel
        }
    }

    static func mark(_ key: String) -> MailboxBrand.Mark {
        switch key {
        case "google": .google
        case "microsoft": .microsoft
        default: MailboxBrand(provider: nil, mailHost: key).mark
        }
    }

    static func family(_ host: String) -> String {
        switch host {
        case "google_workspace", "gmail": "google"
        case "microsoft365", "outlook": "microsoft"
        default: "other"
        }
    }

    /// Families first, then single providers, then anything a newer server added.
    static func ordered(_ keys: some Sequence<String>) -> [String] {
        let order = families + hosts
        return keys.sorted {
            let a = order.firstIndex(of: $0) ?? order.count
            let b = order.firstIndex(of: $1) ?? order.count
            return a == b ? $0 < $1 : a < b
        }
    }

    /// Who hosts a mailbox: the detected host, else read from how it connects and its address.
    static func host(of mailbox: CampaignSenderAccount) -> String {
        let detected = mailbox.mailHost ?? ""
        let known = consumerHost(mailbox.email ?? "")
        if detected == "gmail" || detected == "google_workspace" || (detected.isEmpty && mailbox.provider == "gmail") {
            return known == "gmail" ? "gmail" : "google_workspace"
        }
        if detected == "microsoft365" || (detected.isEmpty && mailbox.provider == "outlook") {
            return known == "outlook" ? "outlook" : "microsoft365"
        }
        return detected.isEmpty ? known : detected
    }

    private static let consumerDomains = [
        ("gmail", #"^(gmail|googlemail)\.com$"#),
        ("outlook", #"^((msn|passport|windowslive)\.com|(hotmail|live|outlook)(\.[a-z]{2,3}){1,2})$"#),
        ("yahoo", #"^((ymail|rocketmail)\.com|yahoo(?!\.co\.jp$)(\.[a-z]{2,3}){1,2})$"#),
        ("aol", #"^(aol|aim)\.com$"#),
        ("icloud", #"^(icloud|me|mac)\.com$"#),
        ("zoho", #"^(zoho\.(com|eu)|zohomail\.(com|eu|in))$"#),
        ("yandex", #"^(ya\.ru|yandex(\.[a-z]{2,3}){1,2})$"#),
        ("proton", #"^(proton\.me|protonmail\.(com|ch)|pm\.me)$"#),
        ("fastmail", #"^fastmail\.(com|fm)$"#),
        ("gmx", #"^gmx(\.[a-z]{2,3}){1,2}$"#),
    ]

    private static func consumerHost(_ address: String) -> String {
        let domain = (address.split(separator: "@").last.map(String.init) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return consumerDomains.first { domain.range(of: $0.1, options: .regularExpression) != nil }?.0 ?? ""
    }
}

// MARK: - Rules

/// A campaign's `esp_rules` exactly as the server sent them. Edits touch only the fields they name,
/// so a provider, action or field this build doesn't know survives a save.
struct CampaignProviderRules: Codable, Hashable, Sendable {
    private(set) var raw: WorkspaceDocument

    static let actions = [
        ("default", "Follow provider matching"), ("any", "Send from any mailbox"), ("prefer", "Prefer these senders"),
        ("only", "Only these senders"), ("never", "Never these senders"), ("skip", "Skip these leads"),
    ]
    static let dailyLimits = 0...5000
    static let mailboxesMax = 500

    init(_ raw: WorkspaceDocument = [:]) { self.raw = raw }

    init(from decoder: Decoder) throws {
        raw = try decoder.singleValueContainer().decode(WorkspaceDocument.self)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(raw)
    }

    func hash(into hasher: inout Hasher) { hasher.combine(Set(raw.keys)) }

    static func selects(_ action: String) -> Bool { ["prefer", "only", "never"].contains(action) }

    static func known(_ action: String) -> Bool { actions.contains { $0.0 == action } }

    // MARK: Reading

    var isEmpty: Bool { raw.isEmpty }
    var keys: [String] { CampaignProvider.ordered(raw.keys) }

    /// A family's single providers that have a rule of their own, which replaces the family's.
    func carvedOut(of family: String) -> [String] {
        keys.filter { !CampaignProvider.isFamily($0) && CampaignProvider.family($0) == family }
    }

    func has(_ key: String) -> Bool { raw[key] != nil }
    func action(_ key: String) -> String { raw.object(key).text("action", "default") }
    func senders(_ key: String) -> [String] { raw.object(key).strings("senders") }
    func mailboxes(_ key: String) -> [String] { raw.object(key).strings("mailboxes") }
    func dailyLimit(_ key: String) -> Int { raw.object(key).int("daily_limit") }

    /// Whether the rule names this mailbox, by id or by its provider.
    func names(_ key: String, _ mailbox: CampaignSenderAccount) -> Bool {
        if mailboxes(key).contains(mailbox.id) { return true }
        let host = CampaignProvider.host(of: mailbox)
        let picked = senders(key)
        return picked.contains(CampaignProvider.family(host)) || (!host.isEmpty && picked.contains(host))
    }

    // MARK: Editing

    private mutating func edit(_ key: String, _ change: (inout WorkspaceDocument) -> Void) {
        var rule = raw.object(key)
        change(&rule)
        raw[key] = .object(rule)
    }

    /// Starts as a skip, or follows provider matching when that would leave nobody to email.
    mutating func add(_ key: String) {
        raw[key] = .object(["action": .string("skip")])
        if skipsEveryone { raw[key] = .object(["action": .string("default")]) }
    }

    mutating func remove(_ key: String) { raw[key] = nil }

    /// Drops only what the server refuses beside the new action.
    mutating func setAction(_ key: String, _ action: String) {
        edit(key) {
            $0["action"] = .string(action)
            if Self.known(action), !Self.selects(action) {
                $0["senders"] = nil
                $0["mailboxes"] = nil
            }
            if action == "skip" { $0["daily_limit"] = nil }
        }
    }

    mutating func setSenders(_ key: String, _ senders: [String]) {
        edit(key) { $0["senders"] = senders.isEmpty ? nil : .strings(senders) }
    }

    mutating func setMailboxes(_ key: String, _ mailboxes: [String]) {
        edit(key) { $0["mailboxes"] = mailboxes.isEmpty ? nil : .strings(mailboxes) }
    }

    mutating func setDailyLimit(_ key: String, _ limit: Int) {
        edit(key) { $0["daily_limit"] = limit == 0 ? nil : .integer(limit) }
    }

    // MARK: Checks

    /// What the server would refuse about one rule; an action from a newer server is left for it to judge.
    func issue(_ key: String) -> String? {
        if !Self.dailyLimits.contains(dailyLimit(key)) { return "Daily limit must be a whole number from 0 to 5000." }
        guard Self.selects(action(key)) else { return nil }
        if senders(key).isEmpty, mailboxes(key).isEmpty { return "Pick at least one provider or mailbox." }
        if mailboxes(key).count > Self.mailboxesMax { return "Pick at most \(Self.mailboxesMax) single mailboxes." }
        return nil
    }

    var skipsEveryone: Bool {
        (CampaignProvider.hosts + ["other"]).allSatisfy { host in
            let key = has(host) ? host : CampaignProvider.family(host)
            return has(key) && action(key) == "skip"
        }
    }

    var valid: Bool { !skipsEveryone && keys.allSatisfy { issue($0) == nil } }

    /// Whether two sets of rules say the same, whatever order their lists come in.
    func matches(_ other: CampaignProviderRules) -> Bool {
        keys == other.keys && keys.allSatisfy { key in
            action(key) == other.action(key) && Set(senders(key)) == Set(other.senders(key))
                && Set(mailboxes(key)) == Set(other.mailboxes(key)) && dailyLimit(key) == other.dailyLimit(key)
        }
    }

    var summary: String {
        isEmpty ? "None" : raw.count == 1 ? "1 rule" : "\(raw.count) rules"
    }
}

// MARK: - Coverage

/// Which of the campaign's mailboxes may write to leads on one provider, as `provider_policy.go` decides it.
struct CampaignProviderCoverage {
    enum Status {
        case covered, fallback, waiting, any, skipped, unknown

        var label: String {
            switch self {
            case .covered: "Covered"
            case .fallback: "Fallback"
            case .waiting: "Waiting"
            case .any: "Any"
            case .skipped: "Skipped"
            case .unknown: "Custom"
            }
        }

        var tone: Tone {
            switch self {
            case .covered: .emerald
            case .fallback: .amber
            case .waiting: .rose
            case .any, .skipped, .unknown: .slate
            }
        }
    }

    enum Use { case match, wildcard, fallback }

    struct Via: Identifiable {
        let family: String
        let count: Int
        let use: Use
        var id: String { family }
    }

    var status: Status
    /// Allowed mailboxes by their own family; empty while anything in the pool may send.
    var via: [Via] = []
    var note: String?

    static func byFamily(_ pool: [CampaignSenderAccount], _ use: (String) -> Use = { _ in .match }) -> [Via] {
        CampaignProvider.families.compactMap { family in
            let count = pool.filter { CampaignProvider.family(CampaignProvider.host(of: $0)) == family }.count
            return count > 0 ? Via(family: family, count: count, use: use(family)) : nil
        }
    }

    static func of(_ key: String, rules: CampaignProviderRules, mode: String, pool: [CampaignSenderAccount]) -> Self {
        let action = rules.has(key) ? rules.action(key) : "default"
        switch action {
        case "skip": return Self(status: .skipped, note: "Not emailed by this campaign")
        case "any": return Self(status: .any)
        case "prefer", "only", "never":
            let wanted = action != "never"
            let allowed = pool.filter { rules.names(key, $0) == wanted }
            if !allowed.isEmpty { return Self(status: .covered, via: byFamily(allowed)) }
            if action == "prefer" { return Self(status: .fallback, via: byFamily(pool) { _ in .fallback }) }
            return Self(status: .waiting, note: "No mailbox allowed")
        case "default": return matched(CampaignProvider.isFamily(key) ? key : CampaignProvider.family(key), mode: mode, pool: pool)
        default: return Self(status: .unknown, note: "This rule is newer than the app")
        }
    }

    private static func matched(_ family: String, mode: String, pool: [CampaignSenderAccount]) -> Self {
        if mode == "off" || family == "other" { return Self(status: .any) }
        let allowed = pool.filter {
            // Until its host is detected, the scheduler knows no family for an IMAP mailbox here, whatever its address.
            let undetected = $0.provider == "smtp_imap" && ($0.mailHost ?? "").isEmpty
            let own = undetected ? "other" : CampaignProvider.family(CampaignProvider.host(of: $0))
            return own == family || (own == "other" && mode == "prefer")
        }
        if !allowed.isEmpty { return Self(status: .covered, via: byFamily(allowed) { $0 == family ? .match : .wildcard }) }
        if mode == "prefer" { return Self(status: .fallback, via: byFamily(pool) { _ in .fallback }) }
        return Self(status: .waiting, note: "No matching mailbox")
    }
}

/// `lead_counts.providers`: the campaign's leads by provider family, under the keys contacts are stored with.
struct CampaignLeadProviders: Codable, Sendable {
    var gmail: Int?
    var outlook: Int?
    var other: Int?
    var undetected: Int?

    func count(_ family: String) -> Int? {
        switch family {
        case "google": gmail
        case "microsoft": outlook
        case "other": other
        default: nil
        }
    }
}

// MARK: - Store

/// The mailboxes a campaign may send from, and its leads by provider, for the coverage and the sender picker.
@MainActor
@Observable
final class CampaignProviderPool {
    private(set) var mailboxes: [CampaignSenderAccount] = []
    /// The mailboxes this campaign resolves to that are active.
    private(set) var pool: [CampaignSenderAccount] = []
    private(set) var leads: CampaignLeadProviders?
    private(set) var loading = false
    /// Every page came back; the verdicts need the whole list.
    private(set) var complete = false
    private(set) var failed = false

    func load(_ api: APIClient, campaign: Campaign, session: SessionStore) async {
        guard let owner = session.workspaceOwner else { return }
        let access = CampaignAccess(session: session)
        guard access.readExtras else { return }
        loading = true
        failed = false
        defer { loading = false }
        let id = campaign.id
        do {
            let (all, explicit) = try await WorkspaceContext.$owner.withValue(owner) {
                async let list = Self.everyMailbox(api)
                async let senders: CampaignSendersPage = api.get("campaigns/\(id)/senders")
                async let seeds = try? WorkspaceQuery("placement/seeds").fetchAll(api)
                // A seed is a placement test inbox and never sends campaign mail.
                let tests = Set((await seeds ?? []).filter { $0.flag("seed") }.map { $0.text("email_account_id") })
                return try await (list.filter { !tests.contains($0.id) }, senders.data ?? [])
            }
            guard !Task.isCancelled, owner == session.workspaceOwner else { return }
            mailboxes = all
            pool = Self.resolve(all, explicit: Set(explicit.filter { $0.enabled != false }.map(\.emailAccountID)), campaign: campaign)
            complete = true
        } catch {
            guard !Task.isCancelled, CampaignReadFailure.classify(error) != .silent else { return }
            failed = !complete
            return
        }
        guard access.readLeads else { return }
        let counts = try? await WorkspaceContext.$owner.withValue(owner) { try await CampaignsStore.fetchLeadCounts(api, campaignID: id) }
        if owner == session.workspaceOwner, let providers = counts?.providers { leads = providers }
    }

    nonisolated private static func everyMailbox(_ api: APIClient) async throws -> [CampaignSenderAccount] {
        var all: [CampaignSenderAccount] = []
        var seen = Set<String>()
        var cursor: String?
        for _ in 0..<100 {
            var query: [String: String?] = ["limit": "200"]
            if let cursor { query["cursor"] = cursor }
            let page: CampaignSenderAccountsPage = try await api.get("emails", query: query)
            for account in page.data ?? [] where seen.insert(account.id).inserted { all.append(account) }
            guard page.pagination?.hasMore != false, let next = page.pagination?.nextCursor, !next.isEmpty, next != cursor else { return all }
            cursor = next
        }
        // Still more after every page allowed: a short list would claim coverage it can't know.
        throw APIError.network(URLError(.cannotParseResponse))
    }

    private static func resolve(_ all: [CampaignSenderAccount], explicit: Set<String>, campaign: Campaign) -> [CampaignSenderAccount] {
        let tags = Set(campaign.emailTags ?? [])
        let active = all.filter { $0.status == "active" }
        let explicit = explicit.intersection(active.map(\.id))
        let picked: [CampaignSenderAccount]
        if explicit.isEmpty, tags.isEmpty {
            picked = campaign.senderStrategy == "explicit" ? [] : active
        } else {
            picked = active.filter { explicit.contains($0.id) || !tags.isDisjoint(with: $0.tags ?? []) }
        }
        return picked
    }
}

import Foundation
import SwiftUI

// MARK: - Email account (Go models.Email / web Inbox)

/// A connected sender mailbox. List responses omit several columns
/// (warmup_reply_rate, warmup_tag, warmup_pool_type, timezone, user_id,
/// worker_id, organization_id come back as zero values), so everything
/// that isn't structurally guaranteed is optional.
struct EmailAccount: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var userID: String?
    var organizationID: String?
    var workerID: String?
    var email: String
    var name: String?
    var signaturePlain: String?
    var signatureHTML: String?
    var signatureSync: Bool?
    var signatureCode: Bool?
    var provider: String?
    var status: String?
    /// Who hosts it (google_workspace, zoho, ...), "" until detected.
    var mailHost: String?
    var authMethod: String?
    /// The inbox vendor it was imported from, if any.
    var vendor: String?
    var avatarURL: String?
    var lastSyncedAt: Date?
    var lastMessageID: Int64?
    var campaignLimit: Int?
    var minWaitTime: Int?
    var replyTo: String?
    var trackingDomain: String?
    var trackingDomainVerified: Bool?
    var trackingDomainVerifiedAt: Date?
    /// Warmup ramp anchor; non-nil means warmup is enabled.
    var warmup: Date?
    /// Non-nil means warmup is paused (ramp progress kept).
    var warmupPausedAt: Date?
    var warmupBase: Int?
    var warmupMax: Int?
    var warmupIncrease: Int?
    var warmupReplyRate: Int?
    var warmupTag: String?
    var warmupPoolType: String?
    var warmupStartTime: String?
    var warmupEndTime: String?
    var warmupDays: Int?
    var timezone: String?
    var tags: [String]?
    var createdAt: Date?
    var updatedAt: Date?

    /// The verified alias it sends as; empty is the mailbox's own address (Gmail only).
    var sendAsEmail: String?
    var domainGrantID: String?
    var vendorConnectionID: String?
    /// Bought in the store; billing for it stays read-only in the app.
    var purchased: Bool?
    var purchaseCancelledAt: Date?
    /// "legacy", "diagnostic" or "off".
    var testMode: String?
    var testSendEnabled: Bool?
    var testReceiveEnabled: Bool?
    var sharedDailyLimit: Int?
    var rollingRecipientLimit: Int?
    var trackDirectMail: Bool?
    /// "unknown", "passing" or "failing".
    var authState: String?
    var authSPF: Bool?
    var authDKIM: Bool?
    var authDMARC: Bool?
    var authDMARCPolicy: String?
    var authReason: String?
    var authCheckedAt: Date?
    var authFailingSince: Date?
    var premiumPoolAdmittedAt: Date?
    /// "auto", "prefer" or "never".
    var premiumPoolPreference: String?
    /// "free", "regular" or "premium", in customer names.
    var warmupTier: String?
    /// "auto" or "manual".
    var warmupVolumeMode: String?
    /// "folder", "inbox" or "archive".
    var warmupPlacement: String?
    var warmupFolder: String?
    var warmupRetentionDays: Int?
    var saveToSent: Bool?
    var relayFolderMoves: Bool?
    var externalWarmup: Bool?

    enum CodingKeys: String, CodingKey {
        case id, email, name, provider, status, warmup, timezone, tags, vendor, purchased
        case mailHost = "mail_host"
        case authMethod = "auth_method"
        case avatarURL = "avatar_url"
        case userID = "user_id"
        case organizationID = "organization_id"
        case workerID = "worker_id"
        case signaturePlain = "signature_plain"
        case signatureHTML = "signature_html"
        case signatureSync = "signature_sync"
        case signatureCode = "signature_code"
        case lastSyncedAt = "last_synced_at"
        case lastMessageID = "last_id"
        case campaignLimit = "campaign_limit"
        case minWaitTime = "min_wait_time"
        case replyTo = "reply_to"
        case trackingDomain = "tracking_domain"
        case trackingDomainVerified = "tracking_domain_verified"
        case trackingDomainVerifiedAt = "tracking_domain_verified_at"
        case warmupPausedAt = "warmup_paused_at"
        case warmupBase = "warmup_base"
        case warmupMax = "warmup_max"
        case warmupIncrease = "warmup_increase"
        case warmupReplyRate = "warmup_reply_rate"
        case warmupTag = "warmup_tag"
        case warmupPoolType = "warmup_pool_type"
        case warmupStartTime = "warmup_start_time"
        case warmupEndTime = "warmup_end_time"
        case warmupDays = "warmup_days"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case sendAsEmail = "send_as_email"
        case domainGrantID = "domain_grant_id"
        case vendorConnectionID = "vendor_connection_id"
        case purchaseCancelledAt = "purchase_cancelled_at"
        case testMode = "test_mode"
        case testSendEnabled = "test_send_enabled"
        case testReceiveEnabled = "test_receive_enabled"
        case sharedDailyLimit = "shared_daily_limit"
        case rollingRecipientLimit = "rolling_recipient_limit"
        case trackDirectMail = "track_direct_mail"
        case authState = "auth_state"
        case authSPF = "auth_spf"
        case authDKIM = "auth_dkim"
        case authDMARC = "auth_dmarc"
        case authDMARCPolicy = "auth_dmarc_policy"
        case authReason = "auth_reason"
        case authCheckedAt = "auth_checked_at"
        case authFailingSince = "auth_failing_since"
        case premiumPoolAdmittedAt = "premium_pool_admitted_at"
        case premiumPoolPreference = "premium_pool_preference"
        case warmupTier = "warmup_tier"
        case warmupVolumeMode = "warmup_volume_mode"
        case warmupPlacement = "warmup_placement"
        case warmupFolder = "warmup_folder"
        case warmupRetentionDays = "warmup_retention_days"
        case saveToSent = "save_to_sent"
        case relayFolderMoves = "relay_folder_moves"
        case externalWarmup = "external_warmup"
    }

    var isOAuth: Bool { provider == "gmail" || provider == "outlook" }
    var isDelegated: Bool { authMethod == "delegated" }
    var isSwitchedOff: Bool { status == "inactive" }
    /// Bought in the store and still paid for.
    var isLivePurchase: Bool { purchased == true && purchaseCancelledAt == nil }

    /// Never started, or stopped: Stop keeps the anchor and sets test participation to off.
    var isWarmupOff: Bool { warmup == nil || testMode == "off" }
    /// Older rows (no mode, or "legacy") send; diagnostic sends only with sending on.
    var diagnosticSendingAllowed: Bool {
        testMode == nil || testMode == "legacy" || testMode == "diagnostic" && testSendEnabled == true
    }
    /// The local setting sends warmup; derived from anchor, pause and participation, never a status string.
    var isWarmingActive: Bool { diagnosticSendingAllowed && warmup != nil && warmupPausedAt == nil }
    /// Set to run but not sending: paused, or receiving only.
    var isWarmupPaused: Bool { !isWarmupOff && (warmupPausedAt != nil || !diagnosticSendingAllowed) }
    /// Sending off without a pause, still receiving warmup mail.
    var isWarmupReceiveOnly: Bool { isWarmupPaused && warmupPausedAt == nil && testReceiveEnabled == true }
    /// Warmup is set to run on a switched-off mailbox, so nothing flows until it is switched back on.
    var isWarmupStoppedBySwitch: Bool { status != nil && status != "active" && !isWarmupOff }

    var warmupState: MailboxWarmupState {
        if isWarmupOff { return .off }
        if isWarmingActive { return .active }
        if isWarmupReceiveOnly { return .receiveOnly }
        return .paused
    }

    var brand: MailboxBrand {
        MailboxBrand(provider: provider, mailHost: mailHost, authMethod: authMethod, vendor: vendor)
    }

    var providerLabel: String { brand.label }

    var statusLabel: String {
        switch status {
        case "active": return "Active"
        case "inactive": return "Off"
        case "revoked": return "Revoked"
        default: return status ?? "Unknown"
        }
    }

    var statusTone: Tone {
        switch status {
        case "active": return .emerald
        case "revoked": return .rose
        default: return .slate
        }
    }

    var senderDomain: String {
        email.split(separator: "@").last.map(String.init) ?? email
    }
}

/// The mailbox a request was made for, checked against every `models.Email` the server answers with before it is adopted.
struct MailboxIdentity: Equatable, Sendable {
    let id: UUID
    /// The workspace it was asked in; nil when unknown, so only the id is compared.
    let organizationID: UUID?

    /// Nil when the id isn't a UUID, so nothing is ever confirmed for it.
    init?(id: String, organizationID: String?) {
        guard let id = UUID(uuidString: id.trimmingCharacters(in: .whitespaces)) else { return nil }
        self.id = id
        self.organizationID = organizationID.flatMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespaces)) }
    }

    /// The mailbox asked for in this member's workspace.
    init?(id: String, owner: WorkspaceOwner?) {
        self.init(id: id, organizationID: owner?.orgID)
    }

    /// Same id, and the same workspace whenever the row names one; older answers may omit it, never name another.
    func confirms(_ row: EmailAccount) -> Bool {
        guard UUID(uuidString: row.id.trimmingCharacters(in: .whitespaces)) == id else { return false }
        let raw = (row.organizationID ?? "").trimmingCharacters(in: .whitespaces)
        if raw.isEmpty { return true }
        guard let named = UUID(uuidString: raw) else { return false }
        // Go's zero UUID is a column the query didn't read, not a workspace.
        if named == Self.zero { return true }
        return organizationID.map { $0 == named } ?? true
    }

    /// A side read that names only the mailbox id answers for this mailbox, compared as a UUID.
    func matches(id raw: String?) -> Bool {
        UUID(uuidString: (raw ?? "").trimmingCharacters(in: .whitespaces)) == id
    }

    private static let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}

/// What a mailbox write reports when its answer names another mailbox or workspace.
enum MailboxRecordCopy {
    static let unconfirmedWrite = "The change was sent, but the server's answer didn't match this mailbox, so it isn't confirmed. Refresh to see where it stands."
    static let mismatchedRead = "The server answered with a different mailbox, so nothing was sent. Refresh and try again."
    static let staleScope = "Your access or workspace changed, so nothing was sent."
}

enum MailboxWarmupState: Equatable {
    case active, receiveOnly, paused, off

    var title: String {
        switch self {
        case .active: return "Warming"
        case .receiveOnly: return "Receiving only"
        case .paused: return "Warmup paused"
        case .off: return "Warmup off"
        }
    }

    var pillText: String {
        switch self {
        case .active: return "warming"
        case .receiveOnly: return "receiving only"
        case .paused: return "paused"
        case .off: return "off"
        }
    }

    var tone: Tone {
        switch self {
        case .active: return .orange
        case .receiveOnly, .paused: return .amber
        case .off: return .slate
        }
    }

    /// What the mailbox does in this state, in one line.
    var detail: String {
        switch self {
        case .active: return "Sends automated diagnostic warmup mail. Receiving follows its own setting."
        case .receiveOnly: return "Receives warmup mail. Sending is off."
        case .paused: return "No warmup mail is sent or received. Ramp progress is kept."
        case .off: return "No warmup mail is sent or received."
        }
    }

    /// The lifecycle route that turns sending back on from here; nil when already warming.
    var resumeAction: String? {
        switch self {
        case .active: return nil
        case .receiveOnly, .paused: return "resume"
        case .off: return "start"
        }
    }
}

/// The consent and outcome copy every warmup lifecycle confirmation shares.
enum MailboxWarmupCopy {
    /// Shown before a start or resume; starting from off also turns on receiving.
    static func startConsent(fromOff: Bool) -> String {
        (fromOff
            ? "This authorizes automated warmup sends and replies, and turns on receiving tests with spam rescue, reads, importance and stars or flags where the provider supports them."
            : "This authorizes automated warmup sends and replies again. Receiving stays as it is set.")
            + " These are disclosed diagnostic tests, not organic engagement, and no reputation or inbox placement result is promised. Provider limits, policies and safety holds still apply."
    }

    static let stopTitle = "Stop warmup?"
    static let stopConsent = "Warmup stops sending and receiving, including receiving tests and campaign health checks, and the reply-gated cold ceiling lifts. Ramp history and safety holds are kept, so starting again resumes the ramp. Pending work is rechecked, but mail a provider already accepted can't be recalled."
}

// MARK: - Account analytics (GET /analytics/accounts[/:id], Go models.EmailAccountStatus)

struct AccountAnalytics: Codable, Identifiable, Sendable {
    var id: String
    var email: String?
    var provider: String?
    var status: String?
    var lastSyncedAt: Date?
    var health: MailboxHealth?
    var errors: [MailboxAccountError]?
    var dailyUsage: MailboxDailyUsage?
    var warmupStatus: WarmupStatus?
    var warmupHealth: MailboxWarmupHealth?
    /// The trailing week's warmup placement at the major providers; nil when nothing was delivered. Not the account's `warmup_placement` folder setting.
    var warmupPlacement: MailboxPlacementRate?
    var inCampaign: Bool?
    /// "authentication", "permanent", "domain_auth", "conflict" or "unknown" while a safety hold stands.
    var sendRecoveryReason: String?
    var sendPause: MailboxSendPause?
    var sendLifecycle: MailboxSendLifecycle?
    var coldRamp: MailboxColdRamp?

    enum CodingKeys: String, CodingKey {
        case id, email, provider, status, health, errors
        case lastSyncedAt = "last_synced_at"
        case dailyUsage = "daily_usage"
        case warmupStatus = "warmup_status"
        case warmupHealth = "warmup_health"
        case warmupPlacement = "warmup_placement"
        case inCampaign = "in_campaign"
        case sendRecoveryReason = "send_recovery_reason"
        case sendPause = "send_pause"
        case sendLifecycle = "send_lifecycle"
        case coldRamp = "cold_ramp"
    }

    /// The first error a reconnect fixes; every credential error is fixed by the same reconnect.
    var credentialError: MailboxAccountError? {
        let codes: Set<String> = ["GOOGLE_AUTHENTICATION_FAILED", "AUTHENTICATION_FAILED", "AUTHORIZATION_FAILED", "INVALID_CREDENTIALS"]
        return errors?.first { codes.contains($0.errorCode ?? "") }
    }
}

/// Why a provider stopped this mailbox sending, and when it starts again.
struct MailboxSendPause: Codable, Hashable, Sendable {
    var reason: String?
    var held: Bool?
    var until: Date?
    var retryAt: Date?
    var providerMessage: String?
    var resumable: Bool?

    enum CodingKeys: String, CodingKey {
        case reason, held, until, resumable
        case retryAt = "retry_at"
        case providerMessage = "provider_message"
    }

    /// When sending starts again: the end of a timed pause, or a held mailbox's next try.
    var resumesAt: Date? { held == true ? retryAt : until }

    /// What happened, and the one thing that helps.
    var copy: (title: String, body: String, action: Action) {
        switch reason {
        case "rate_limited":
            ("Paused: the provider asked this mailbox to slow down",
             "The provider is limiting how fast this mailbox can send. Warmbly resumes on its own; a limit that repeats pauses it for longer, up to 2 hours. Other mailboxes keep sending and no lead loses an attempt.", .wait)
        case "daily_limit":
            ("Paused: daily sending limit reached",
             "The provider says this mailbox used its sending quota. Warmbly waits for the reset, or 24 hours when none is given. If this repeats, lower the mailbox's daily cap.", .resume)
        case "sender_blocked":
            ("Paused: the provider restricted this mailbox",
             "The provider is refusing mail from this account, often after unusual activity. Check the account with your provider. Warmbly tries again after the pause, waiting longer each time, up to a day.", .resume)
        case "domain_auth":
            ("Paused: the sending domain failed authentication",
             "A receiving server refused mail because the domain's SPF, DKIM or DMARC records did not pass. Fix the DNS records, then resume. A domain whose check was failing also resumes on its own once it passes.", .fixDNS)
        case "permanent":
            ("Paused: the mail server refused this mailbox",
             "The mail server refused to send for this account. Fix the account with your provider, then resume. Warmbly also tries one send on its own after 3 hours, waiting longer after each refusal.", .resume)
        case "authentication":
            ("Paused: the mail server refused the sign-in",
             "The server refused this mailbox's login when it last sent. Reconnect it with its current password or authorization to resume sending.", .reconnect)
        case "retry":
            ("Briefly paused: the mail server had a temporary problem",
             "The mail server could not take a send just now. Warmbly resumes in a few minutes on its own.", .wait)
        default:
            ("Briefly paused after a refused send",
             "The provider refused a send from this mailbox. Warmbly resumes on its own when the pause ends.", .wait)
        }
    }

    enum Action { case resume, fixDNS, reconnect, wait }
}

/// Why a mailbox is out of campaign rotation: "resting" on its own, "reserve" when held.
struct MailboxSendLifecycle: Codable, Hashable, Sendable {
    var state: String?
    var since: Date?
    var reason: String?
}

/// Why the cold cap sits below the configured one.
struct MailboxColdRamp: Codable, Hashable, Sendable {
    var ceiling: Int?
    var mailboxCap: Int?
    var daysToFullCap: Int?
    var held: Bool?

    enum CodingKeys: String, CodingKey {
        case ceiling, held
        case mailboxCap = "mailbox_cap"
        case daysToFullCap = "days_to_full_cap"
    }
}

struct MailboxHealth: Codable, Sendable {
    /// "healthy" | "warning" | "error"
    var status: String?
    /// 0-100
    var score: Int?
    var issues: [String]?

    enum CodingKeys: String, CodingKey {
        case status, score, issues
    }

    var tone: Tone {
        switch status {
        case "healthy": return .emerald
        case "warning": return .amber
        case "error": return .rose
        default: return .slate
        }
    }

    var label: String {
        switch status {
        case "healthy": return "Healthy"
        case "warning": return "At risk"
        case "error": return "Issue"
        default: return "Unknown"
        }
    }

    var hasIssue: Bool { status == "warning" || status == "error" }
}

struct MailboxAccountError: Codable, Identifiable, Sendable {
    var id: String
    var errorCode: String?
    var severity: String?
    var title: String?
    var message: String?
    var actionRequired: String?
    var createdAt: Date?
    /// "send", "sync" or "unknown".
    var operation: String?

    enum CodingKeys: String, CodingKey {
        case id, severity, title, message, operation
        case errorCode = "error_code"
        case actionRequired = "action_required"
        case createdAt = "created_at"
    }

    var tone: Tone { severity?.uppercased() == "CRITICAL" ? .rose : .amber }
}

struct MailboxDailyUsage: Codable, Sendable {
    /// "YYYY-MM-DD"
    var date: String?
    var campaignSent: Int?
    var campaignLimit: Int?
    var warmupSent: Int?
    var warmupLimit: Int?

    enum CodingKeys: String, CodingKey {
        case date
        case campaignSent = "campaign_sent"
        case campaignLimit = "campaign_limit"
        case warmupSent = "warmup_sent"
        case warmupLimit = "warmup_limit"
    }

    /// The server's day is UTC, so a row from yesterday never reads as today.
    var isToday: Bool { date == Self.utcToday() }

    static func utcToday(_ now: Date = .now) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// Where a mailbox's warmup mail landed at Google, Microsoft and Yahoo over the trailing week (Go models.WarmupPlacementRate).
struct MailboxPlacementRate: Codable, Sendable {
    struct Metric: Codable, Sendable {
        /// "percent" or "ratio".
        var unit: String?
        var value: Double?
        var numerator: Int?
        var denominator: Int?
    }

    var windowDays: Int?
    var minSample: Int?
    var delivered: Int?
    /// Percent from 0 to 100; nil until `delivered` reaches `minSample`.
    var inboxRate: Double?
    /// "good", "fair", "poor", "collecting" or "none".
    var band: String?
    var metric: Metric?

    enum CodingKeys: String, CodingKey {
        case delivered, band, metric
        case windowDays = "window_days"
        case minSample = "min_sample"
        case inboxRate = "inbox_rate"
    }

    /// The reported percent, preferring the metric's unrounded value, or nil below the sample floor.
    var percent: Double? {
        guard let inboxRate else { return nil }
        guard let value = metric?.value else { return inboxRate }
        switch metric?.unit {
        case "percent": return value
        case "ratio": return value * 100
        default: return inboxRate
        }
    }
}

struct WarmupStatus: Codable, Sendable {
    var enabled: Bool?
    var paused: Bool?
    var pausedAt: Date?
    var startedAt: Date?
    var currentVolume: Int?
    var targetVolume: Int?
    var maxVolume: Int?
    /// Configured percent of warmup sends that should receive a synthetic reply.
    var replyRate: Int?
    var daysActive: Int?
    var rampHold: RampHold?
    var partnerLimit: PartnerLimit?
    var sendFailure: SendFailure?
    var nextSendAt: Date?

    enum CodingKeys: String, CodingKey {
        case enabled, paused
        case pausedAt = "paused_at"
        case startedAt = "started_at"
        case currentVolume = "current_volume"
        case targetVolume = "target_volume"
        case maxVolume = "max_volume"
        case replyRate = "reply_rate"
        case daysActive = "days_active"
        case rampHold = "ramp_hold"
        case partnerLimit = "partner_limit"
        case sendFailure = "send_failure"
        case nextSendAt = "next_send_at"
    }

    /// A recent junk placement holding the ramp; `volumeCut` also trims today's target.
    struct RampHold: Codable, Sendable {
        var placements: Int?
        var sends: Int?
        var volumeCut: Bool?
        var resumesAt: Date?

        enum CodingKeys: String, CodingKey {
            case placements, sends
            case volumeCut = "volume_cut"
            case resumesAt = "resumes_at"
        }
    }

    /// Today's target held below the ramp by the partners still reachable.
    struct PartnerLimit: Codable, Sendable {
        var reachable: Int?
        var rampTarget: Int?

        enum CodingKeys: String, CodingKey {
            case reachable
            case rampTarget = "ramp_target"
        }
    }

    /// The newest warmup send was refused and none has gone out since.
    struct SendFailure: Codable, Sendable {
        var message: String?
        var at: Date?
        var kind: String?
    }
}

struct MailboxWarmupHealth: Codable, Sendable {
    /// "healthy" | "watch" | "throttled" | "quarantined" | "blocked"
    var state: String?
    var score: Double?
    var reason: String?
    var spamScore: Int?
    var blockedUntil: Date?
    var evaluatedAt: Date?
    /// "top" is the Premium pool, "premium" the Regular pool, "free" the free one.
    var poolType: String?
    /// "cloud" when Warmbly Cloud warms it and reported this standing.
    var source: String?
    var partnerMailboxes7d: Int?
    var partnerDomains7d: Int?
    var partnerOrganizations7d: Int?
    var received7d: Int?
    var senders7d: Int?

    enum CodingKeys: String, CodingKey {
        case state, score, reason, source
        case spamScore = "spam_score"
        case blockedUntil = "blocked_until"
        case evaluatedAt = "evaluated_at"
        case poolType = "pool_type"
        case partnerMailboxes7d = "partner_mailboxes_7d"
        case partnerDomains7d = "partner_domains_7d"
        case partnerOrganizations7d = "partner_organizations_7d"
        case received7d = "received_7d"
        case senders7d = "senders_7d"
    }

    var poolLabel: String? {
        switch poolType {
        case "top": "Premium pool"
        case "premium": "Regular pool"
        case "free": "Free pool"
        default: nil
        }
    }

    var stateLabel: String {
        switch state {
        case "healthy": return "Healthy"
        case "watch": return "Watch"
        case "throttled": return "Throttled"
        case "quarantined": return "Quarantined"
        case "blocked": return "Blocked"
        default: return state ?? "Unknown"
        }
    }

    var tone: Tone {
        switch state {
        case "healthy": return .emerald
        case "watch", "throttled": return .amber
        case "quarantined", "blocked": return .rose
        default: return .slate
        }
    }

    var isDegraded: Bool { state != nil && state != "healthy" }
}

// MARK: - Domain auth check (GET /emails/:id/auth-check)

struct AuthCheckResult: Codable, Sendable {
    var domain: String?
    var spfFound: Bool?
    var spfRecord: String?
    var dkimFound: Bool?
    var dkimSelectors: [String]?
    var dmarcFound: Bool?
    var dmarcPolicy: String?
    var allAligned: Bool?
    var summary: String?
    /// "found" or "undetermined"; a miss is unverified, never missing.
    var dkimStatus: String?
    var dmarcDomain: String?
    var dmarcInherited: Bool?
    /// DNS could not answer, so the result is unknown rather than failing.
    var lookupError: Bool?

    enum CodingKeys: String, CodingKey {
        case domain, summary
        case dkimStatus = "dkim_status"
        case dmarcDomain = "dmarc_domain"
        case dmarcInherited = "dmarc_inherited"
        case lookupError = "lookup_error"
        case spfFound = "spf_found"
        case spfRecord = "spf_record"
        case dkimFound = "dkim_found"
        case dkimSelectors = "dkim_selectors"
        case dmarcFound = "dmarc_found"
        case dmarcPolicy = "dmarc_policy"
        case allAligned = "all_aligned"
    }
}

// MARK: - Warmup ban status (GET /emails/:id/warmup/ban-status)

struct MailboxBanStatus: Codable, Sendable {
    var emailAccountID: String?
    var blocked: Bool?
    var healthState: String?
    var reason: String?
    var blockedAt: Date?
    var blockedUntil: Date?
    var canAppeal: Bool?
    var pendingAppeal: Bool?

    enum CodingKeys: String, CodingKey {
        case blocked, reason
        case emailAccountID = "email_account_id"
        case healthState = "health_state"
        case blockedAt = "blocked_at"
        case blockedUntil = "blocked_until"
        case canAppeal = "can_appeal"
        case pendingAppeal = "pending_appeal"
    }
}

struct MailboxAppealResponse: Codable, Sendable {
    var appealID: String?

    enum CodingKeys: String, CodingKey {
        case appealID = "appeal_id"
    }
}

// MARK: - Warmup analytics (GET /analytics/warmup)

struct MailboxWarmupAnalytics: Codable, Sendable {
    var emailAccountID: String?
    var email: String?
    var dateRange: MailboxDateRange?
    var summary: MailboxWarmupSummary?
    var dailyStats: [MailboxWarmupDailyStat]?

    enum CodingKeys: String, CodingKey {
        case email, summary
        case emailAccountID = "email_account_id"
        case dateRange = "date_range"
        case dailyStats = "daily_stats"
    }
}

struct MailboxDateRange: Codable, Sendable {
    var from: Date?
    var to: Date?

    enum CodingKeys: String, CodingKey {
        case from, to
    }
}

struct MailboxWarmupSummary: Codable, Sendable {
    var totalSent: Int?
    var totalReplied: Int?
    var averageDaily: Double?
    var replyRate: Double?
    /// Actual sends divided by planned target volume for the selected active days.
    var targetProgress: Double?
    var daysActive: Int?

    enum CodingKeys: String, CodingKey {
        case totalSent = "total_sent"
        case totalReplied = "total_replied"
        case averageDaily = "average_daily"
        case replyRate = "reply_rate"
        case targetProgress = "target_progress"
        case daysActive = "days_active"
    }
}

struct MailboxWarmupDailyStat: Codable, Sendable {
    /// "YYYY-MM-DD"
    var date: String?
    var emailsSent: Int?
    var emailsReplied: Int?
    var targetVolume: Int?

    enum CodingKeys: String, CodingKey {
        case date
        case emailsSent = "emails_sent"
        case emailsReplied = "emails_replied"
        case targetVolume = "target_volume"
    }

    var day: Date? { MailboxFormat.parseDay(date ?? "") }
}

// MARK: - Connect / onboarding (POST /emails/onboarding/*)

/// One SMTP or IMAP endpoint of the SMTP/IMAP connect body.
struct MailboxServerCredentials: Encodable {
    var username: String
    var password: String
    var host: String
    var port: Int
    /// `tls` or `starttls`; the server infers it from the port when absent.
    var security: String?
}

/// `POST /emails/onboarding/smtp-imap` body.
struct MailboxSMTPConnectBody: Encodable {
    var email: String
    var name: String
    var smtp: MailboxServerCredentials
    var imap: MailboxServerCredentials
}

// MARK: - Tracking domain (PATCH /emails/:id/track)

struct MailboxTrackingStatus: Codable, Sendable {
    var trackingDomain: String?
    var trackingDomainVerified: Bool?
    var trackingDomainVerifiedAt: Date?

    enum CodingKeys: String, CodingKey {
        case trackingDomain = "tracking_domain"
        case trackingDomainVerified = "tracking_domain_verified"
        case trackingDomainVerifiedAt = "tracking_domain_verified_at"
    }
}

// MARK: - PATCH /emails/:id body (all fields optional; nil = omit)

struct MailboxUpdateBody: Encodable {
    var name: String?
    var signaturePlain: String?
    var signatureHTML: String?
    var signatureSync: Bool?
    var signatureCode: Bool?
    var status: String?
    var campaignLimit: Int?
    var minWaitTime: Int?
    var replyTo: String?
    var warmupBase: Int?
    var warmupMax: Int?
    var warmupIncrease: Int?
    var warmupReplyRate: Int?
    var warmupTag: String?
    var warmupStartTime: String?
    var warmupEndTime: String?
    var warmupDays: Int?
    var tags: [String]?
    /// Empty clears it back to the mailbox's own address.
    var sendAsEmail: String?
    /// IANA zone; empty means not configured.
    var timezone: String?
    var warmupVolumeMode: String?
    var warmupPlacement: String?
    var warmupFolder: String?
    var warmupRetentionDays: Int?
    var saveToSent: Bool?
    var relayFolderMoves: Bool?
    var externalWarmup: Bool?

    enum CodingKeys: String, CodingKey {
        case name, status, tags, timezone
        case sendAsEmail = "send_as_email"
        case warmupVolumeMode = "warmup_volume_mode"
        case warmupPlacement = "warmup_placement"
        case warmupFolder = "warmup_folder"
        case warmupRetentionDays = "warmup_retention_days"
        case saveToSent = "save_to_sent"
        case relayFolderMoves = "relay_folder_moves"
        case externalWarmup = "external_warmup"
        case signaturePlain = "signature_plain"
        case signatureHTML = "signature_html"
        case signatureSync = "signature_sync"
        case signatureCode = "signature_code"
        case campaignLimit = "campaign_limit"
        case minWaitTime = "min_wait_time"
        case replyTo = "reply_to"
        case warmupBase = "warmup_base"
        case warmupMax = "warmup_max"
        case warmupIncrease = "warmup_increase"
        case warmupReplyRate = "warmup_reply_rate"
        case warmupTag = "warmup_tag"
        case warmupStartTime = "warmup_start_time"
        case warmupEndTime = "warmup_end_time"
        case warmupDays = "warmup_days"
    }
}

// MARK: - PATCH /emails/tags (bulk tag add/remove, set semantics)

struct MailboxBulkTagsBody: Encodable {
    var emailIDs: [String]
    var addTags: [String]?
    var removeTags: [String]?

    enum CodingKeys: String, CodingKey {
        case emailIDs = "email_ids"
        case addTags = "add_tags"
        case removeTags = "remove_tags"
    }
}

struct MailboxBulkTagsResponse: Codable, Sendable {
    var updated: Int?
}

// MARK: - Formatting helpers

enum MailboxFormat {
    static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func parseDay(_ raw: String) -> Date? {
        day.date(from: raw)
    }

    /// Min-gap seconds as terse copy: "600 s" or "10 min".
    static func gap(_ seconds: Int) -> String {
        if seconds >= 60, seconds % 60 == 0 { return "\(seconds / 60) min" }
        return "\(seconds) s"
    }

    /// Weekday bitmask (bit 0 = Sunday, matching Go's time.Weekday in the
    /// scheduler); 0 or 127 = every day. Rendered Mon-first.
    static func weekdays(_ mask: Int) -> String {
        guard mask > 0, mask < 127 else { return "every day" }
        let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let monFirst = [1, 2, 3, 4, 5, 6, 0]
        let picked = monFirst.filter { mask & (1 << $0) != 0 }.map { names[$0] }
        return picked.joined(separator: " ")
    }
}

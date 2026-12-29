import Foundation

// MARK: - Period

/// Dashboard range tabs, mirroring the web's 7d | 30d | 90d toggle.
enum AnalyticsPeriod: String, CaseIterable, Identifiable {
    case week = "7d"
    case month = "30d"
    case quarter = "90d"

    var id: String { rawValue }

    var days: Int {
        switch self {
        case .week: 7
        case .month: 30
        case .quarter: 90
        }
    }
}

// MARK: - Formatting helpers

enum AnalyticsDay {
    /// Chart dates are plain "YYYY-MM-DD" strings (UTC days server-side).
    static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func parse(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        return formatter.date(from: raw)
    }

    static func string(from date: Date) -> String {
        formatter.string(from: date)
    }
}

enum AnalyticsFmt {
    /// Server rates are already on the 0-100 percent scale.
    static func rate(_ value: Double?) -> String {
        guard let value else { return "–" }
        if value == 0 { return "0%" }
        if value < 1 { return String(format: "%.2f%%", value) }
        return String(format: "%.1f%%", value)
    }

    static func count(_ value: Int?) -> String {
        WFormat.compact(value ?? 0)
    }

    /// A count the server reported; "–" when it sent none, so absence never reads as 0.
    static func reported(_ value: Int?) -> String {
        value.map { WFormat.compact($0) } ?? "–"
    }
}

/// `{"data": [...]}` envelope where `data` may be JSON null.
struct AnalyticsDataEnvelope<T: Codable & Sendable>: Codable, Sendable {
    var data: [T]?
    var pagination: Pagination?
}

/// Sends and engagement summed over a run of days.
struct AnalyticsTotals: Equatable, Sendable {
    var sent = 0
    var opens = 0
    var clicks = 0
    var replies = 0

    var openRate: Double? { sent > 0 ? Double(opens) / Double(sent) * 100 : nil }
    var clickRate: Double? { sent > 0 ? Double(clicks) / Double(sent) * 100 : nil }
    var replyRate: Double? { sent > 0 ? Double(replies) / Double(sent) * 100 : nil }

    /// The `days` UTC days ending `days` ago, summed from a longer trend.
    static func before(days: Int, in trend: [AnalyticsTrendPoint]) -> AnalyticsTotals {
        let today = TrendDay.utc.startOfDay(for: .now)
        guard let end = TrendDay.utc.date(byAdding: .day, value: -days, to: today),
              let start = TrendDay.utc.date(byAdding: .day, value: -(days * 2 - 1), to: today) else { return .init() }
        var totals = AnalyticsTotals()
        for point in trend {
            guard let day = AnalyticsDay.parse(point.date.map { String($0.prefix(10)) }), day >= start, day <= end else { continue }
            totals.sent += point.sent ?? 0
            totals.opens += point.opens ?? 0
            totals.clicks += point.clicks ?? 0
            totals.replies += point.replies ?? 0
        }
        return totals
    }
}

// MARK: - Dashboard (GET analytics/dashboard)

struct DashboardAnalytics: Codable, Sendable {
    var period: String?
    var overallStats: AnalyticsOverallStats?
    var recentActivity: [AnalyticsActivityItem]?
    var topCampaigns: [AnalyticsTopCampaign]?
    var accountHealth: AnalyticsAccountHealthCounts?
    var dailyTrend: [AnalyticsTrendPoint]?
    /// The campaign filter the campaign sections were computed for; nil
    /// when they cover the whole workspace.
    var scope: AnalyticsDashboardScope?
    /// Today's cold sending capacity for the whole workspace; never sent to a restricted member, and never narrowed by a filter.
    var capacityToday: AnalyticsSendCapacity?

    enum CodingKeys: String, CodingKey {
        case period, scope
        case overallStats = "overall_stats"
        case recentActivity = "recent_activity"
        case topCampaigns = "top_campaigns"
        case accountHealth = "account_health"
        case dailyTrend = "daily_trend"
        case capacityToday = "capacity_today"
    }
}

/// What the workspace's mailboxes can send today under the scheduler's own clamps.
struct AnalyticsSendCapacity: Codable, Sendable {
    var capacity: Int?
    var remainingToday: Int?
    /// The same mailboxes' configured caps added up; above `capacity` while ramps or holds clamp them.
    var configuredCeiling: Int?
    var mailboxes: Int?
    /// Attached mailboxes that cannot send today.
    var held: Int?

    enum CodingKeys: String, CodingKey {
        case capacity, mailboxes, held
        case remainingToday = "remaining_today"
        case configuredCeiling = "configured_ceiling"
    }
}

/// Campaigns and folders the overview is narrowed to; the server unions
/// them and counts each campaign once. Empty means every campaign.
struct AnalyticsCampaignFilter: Equatable, Sendable {
    var campaigns: Set<String> = []
    var folders: Set<String> = []

    var isEmpty: Bool { campaigns.isEmpty && folders.isEmpty }
}

/// The requested campaigns and folders that belong to the workspace, and
/// how many distinct campaigns they cover together.
struct AnalyticsDashboardScope: Codable, Sendable {
    var campaigns: [AnalyticsScopeItem]?
    var folders: [AnalyticsScopeItem]?
    var campaignCount: Int?

    enum CodingKeys: String, CodingKey {
        case campaigns, folders
        case campaignCount = "campaign_count"
    }
}

struct AnalyticsScopeItem: Codable, Sendable {
    var id: String
    var name: String?
}

struct AnalyticsOverallStats: Codable, Sendable {
    var totalEmailsSent: Int?
    var totalOpens: Int?
    /// Subset of opens from automated fetchers (Apple MPP etc.).
    var machineOpens: Int?
    var totalClicks: Int?
    /// Steps whose only clicks came from automated link checkers; not part of `totalClicks`.
    var machineClicks: Int?
    var totalReplies: Int?
    var totalBounces: Int?
    /// Sends that carried an open pixel or tracked links; the open and click rates are taken over these.
    var openTrackedSent: Int?
    var clickTrackedSent: Int?
    var openRate: Double?
    var clickRate: Double?
    var replyRate: Double?
    var bounceRate: Double?
    var activeCampaigns: Int?
    var activeAccounts: Int?

    enum CodingKeys: String, CodingKey {
        case totalEmailsSent = "total_emails_sent"
        case totalOpens = "total_opens"
        case machineOpens = "machine_opens"
        case totalClicks = "total_clicks"
        case machineClicks = "machine_clicks"
        case totalReplies = "total_replies"
        case totalBounces = "total_bounces"
        case openTrackedSent = "open_tracked_sent"
        case clickTrackedSent = "click_tracked_sent"
        case openRate = "open_rate"
        case clickRate = "click_rate"
        case replyRate = "reply_rate"
        case bounceRate = "bounce_rate"
        case activeCampaigns = "active_campaigns"
        case activeAccounts = "active_accounts"
    }
}

struct AnalyticsActivityItem: Codable, Sendable {
    /// "sent" | "opened" | "clicked" | "replied" | "bounced"
    var type: String?
    var campaignID: String?
    var campaignName: String?
    var contactEmail: String?
    var contactID: String?
    var timestamp: Date?
    var link: String?
    /// The mailbox the step went out from; withheld from a restricted member when it is outside their grants.
    var senderID: String?
    var senderEmail: String?

    enum CodingKeys: String, CodingKey {
        case type, timestamp, link
        case campaignID = "campaign_id"
        case campaignName = "campaign_name"
        case contactEmail = "contact_email"
        case contactID = "contact_id"
        case senderID = "sender_id"
        case senderEmail = "sender_email"
    }

    /// A zero UUID is how the server writes "no contact".
    var linkedContactID: String? {
        guard let contactID, !contactID.isEmpty, contactID != "00000000-0000-0000-0000-000000000000" else { return nil }
        return contactID
    }

    var linkedCampaignID: String? {
        guard let campaignID, !campaignID.isEmpty, campaignID != "00000000-0000-0000-0000-000000000000" else { return nil }
        return campaignID
    }
}

struct AnalyticsTopCampaign: Codable, Sendable, Identifiable {
    var campaignID: String?
    var name: String?
    var status: String?
    var emailsSent: Int?
    /// Sends that carried an open pixel; the open rate is taken over these.
    var openTrackedSent: Int?
    var clickTrackedSent: Int?
    var openRate: Double?
    var clickRate: Double?
    var replyRate: Double?

    var id: String { campaignID ?? name ?? "" }

    enum CodingKeys: String, CodingKey {
        case name, status
        case campaignID = "campaign_id"
        case emailsSent = "emails_sent"
        case openTrackedSent = "open_tracked_sent"
        case clickTrackedSent = "click_tracked_sent"
        case openRate = "open_rate"
        case clickRate = "click_rate"
        case replyRate = "reply_rate"
    }
}

struct AnalyticsAccountHealthCounts: Codable, Sendable {
    var totalAccounts: Int?
    var healthyAccounts: Int?
    var warningAccounts: Int?
    var errorAccounts: Int?

    enum CodingKeys: String, CodingKey {
        case totalAccounts = "total_accounts"
        case healthyAccounts = "healthy_accounts"
        case warningAccounts = "warning_accounts"
        case errorAccounts = "error_accounts"
    }
}

struct AnalyticsTrendPoint: Codable, Sendable {
    var date: String?
    var sent: Int?
    var opens: Int?
    var clicks: Int?
    var replies: Int?

    enum CodingKeys: String, CodingKey {
        case date, sent, opens, clicks, replies
    }
}

// MARK: - Deliverability (GET analytics/deliverability)

struct DeliverabilitySummary: Codable, Sendable {
    var from: Date?
    var to: Date?
    var eventsTotal: Int?
    var bounceCount: Int?
    var complaintCount: Int?
    var unsubscribeCount: Int?
    var replyCount: Int?
    var openCount: Int?
    var clickCount: Int?
    var suppressedRecipients: Int?
    var dlqPending: Int?
    var intentPositive: Int?
    var intentNegative: Int?
    var intentOutOfOffice: Int?
    var intentQuestion: Int?
    var intentNeutral: Int?
    var intentAutomated: Int?
    var score: Int?
    var emailsSent: Int?
    var bounceRate: Double?
    var complaintRate: Double?
    var openRate: Double?
    var clickRate: Double?
    var replyRate: Double?
    /// Nil when no seed samples exist in the window.
    var spamPlacementRate: Double?
    var inboxPlacementRate: Double?
    var placementSamples: Int?
    /// "healthy" | "warning" | "quarantine" | "blocked"
    var band: String?
    var timeseries: [AnalyticsDeliverabilityPoint]?
    var byMailbox: [AnalyticsDeliverabilityMailbox]?
    var byCampaign: [AnalyticsDeliverabilityCampaign]?
    /// Deliberate seed placement tests, per recipient provider.
    var byProvider: [AnalyticsSeedProvider]?
    /// Verified warmup arrivals per recipient mail host; not seed tests.
    var warmupPlacement: [AnalyticsWarmupHost]?

    /// Whether any signal exists in the window; the score means nothing before one does.
    var hasActivity: Bool {
        (emailsSent ?? 0) > 0 || (eventsTotal ?? 0) > 0 || (placementSamples ?? 0) > 0 || !(warmupPlacement ?? []).isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case from, to, band, timeseries
        case byProvider = "by_provider"
        case warmupPlacement = "warmup_placement"
        case eventsTotal = "events_total"
        case bounceCount = "bounce_count"
        case complaintCount = "complaint_count"
        case unsubscribeCount = "unsubscribe_count"
        case replyCount = "reply_count"
        case openCount = "open_count"
        case clickCount = "click_count"
        case suppressedRecipients = "suppressed_recipients"
        case dlqPending = "dlq_pending"
        case intentPositive = "intent_positive"
        case intentNegative = "intent_negative"
        case intentOutOfOffice = "intent_out_of_office"
        case intentQuestion = "intent_question"
        case intentNeutral = "intent_neutral"
        case intentAutomated = "intent_automated"
        case score
        case emailsSent = "emails_sent"
        case bounceRate = "bounce_rate"
        case complaintRate = "complaint_rate"
        case openRate = "open_rate"
        case clickRate = "click_rate"
        case replyRate = "reply_rate"
        case spamPlacementRate = "spam_placement_rate"
        case inboxPlacementRate = "inbox_placement_rate"
        case placementSamples = "placement_samples"
        case byMailbox = "by_mailbox"
        case byCampaign = "by_campaign"
    }
}

struct AnalyticsDeliverabilityPoint: Codable, Sendable {
    var date: String?
    var sent: Int?
    var bounces: Int?
    var complaints: Int?
    var opens: Int?
    var clicks: Int?
    var replies: Int?
    var unsubscribes: Int?

    enum CodingKeys: String, CodingKey {
        case date, sent, bounces, complaints, opens, clicks, replies, unsubscribes
    }
}

struct AnalyticsDeliverabilityMailbox: Codable, Sendable, Identifiable {
    var emailAccountID: String?
    var email: String?
    var sent: Int?
    var bounces: Int?
    var complaints: Int?
    var bounceRate: Double?
    var complaintRate: Double?
    var band: String?

    var id: String { emailAccountID ?? email ?? "" }

    enum CodingKeys: String, CodingKey {
        case email, sent, bounces, complaints, band
        case emailAccountID = "email_account_id"
        case bounceRate = "bounce_rate"
        case complaintRate = "complaint_rate"
    }
}

struct AnalyticsDeliverabilityCampaign: Codable, Sendable, Identifiable {
    var campaignID: String?
    var name: String?
    var sent: Int?
    var bounces: Int?
    var complaints: Int?
    var bounceRate: Double?
    var complaintRate: Double?
    var band: String?

    var id: String { campaignID ?? name ?? "" }

    enum CodingKeys: String, CodingKey {
        case name, sent, bounces, complaints, band
        case campaignID = "campaign_id"
        case bounceRate = "bounce_rate"
        case complaintRate = "complaint_rate"
    }
}

/// One recipient provider's seed placement test results in the window.
struct AnalyticsSeedProvider: Codable, Sendable, Identifiable {
    var provider: String?
    var label: String?
    var samples: Int?
    var inbox: Int?
    var promotions: Int?
    var spam: Int?
    var other: Int?
    /// Copies that never arrived.
    var missing: Int?
    var inboxRate: Double?
    var spamRate: Double?

    var id: String { provider ?? label ?? "" }

    var name: String {
        if let label, !label.isEmpty { return label }
        switch provider {
        case "gmail": return "Gmail"
        case "outlook": return "Outlook"
        case "smtp_imap": return "IMAP / SMTP"
        case let value?: return value.isEmpty ? "Other" : value
        case nil: return "Other"
        }
    }

    enum CodingKeys: String, CodingKey {
        case provider, label, samples, inbox, promotions, spam, other, missing
        case inboxRate = "inbox_rate"
        case spamRate = "spam_rate"
    }
}

/// One recipient mail host's verified warmup arrivals and how many were filed as spam.
struct AnalyticsWarmupHost: Codable, Sendable, Identifiable {
    var provider: String?
    var label: String?
    var delivered: Int?
    var spam: Int?
    var inboxRate: Double?
    var spamRate: Double?

    var id: String { provider ?? label ?? "" }

    enum CodingKeys: String, CodingKey {
        case provider, label, delivered, spam
        case inboxRate = "inbox_rate"
        case spamRate = "spam_rate"
    }
}

// MARK: - Warmup (GET analytics/warmup)

struct WarmupAnalytics: Codable, Sendable {
    var emailAccountID: String?
    var email: String?
    var dateRange: AnalyticsDateRange?
    var summary: AnalyticsWarmupSummary?
    var dailyStats: [AnalyticsWarmupDay]?

    enum CodingKeys: String, CodingKey {
        case email, summary
        case emailAccountID = "email_account_id"
        case dateRange = "date_range"
        case dailyStats = "daily_stats"
    }
}

struct AnalyticsDateRange: Codable, Sendable {
    var from: Date?
    var to: Date?

    enum CodingKeys: String, CodingKey {
        case from, to
    }
}

struct AnalyticsWarmupSummary: Codable, Sendable {
    var totalSent: Int?
    var totalReplied: Int?
    /// Verified warmup mail that arrived from partners in the range.
    var totalReceived: Int?
    var averageDaily: Double?
    var replyRate: Double?
    /// Actual sends divided by planned target volume for the selected active days.
    var targetProgress: Double?
    var daysActive: Int?

    enum CodingKeys: String, CodingKey {
        case totalSent = "total_sent"
        case totalReplied = "total_replied"
        case totalReceived = "total_received"
        case averageDaily = "average_daily"
        case replyRate = "reply_rate"
        case targetProgress = "target_progress"
        case daysActive = "days_active"
    }
}

struct AnalyticsWarmupDay: Codable, Sendable {
    var date: String?
    var emailsSent: Int?
    var emailsReplied: Int?
    var targetVolume: Int?
    var emailsReceived: Int?
    /// Whether the mailboxes had a warmup plan that day.
    var active: Bool?

    enum CodingKeys: String, CodingKey {
        case date, active
        case emailsSent = "emails_sent"
        case emailsReplied = "emails_replied"
        case emailsReceived = "emails_received"
        case targetVolume = "target_volume"
    }
}

// MARK: - Account health (GET analytics/accounts)

struct AccountHealthRow: Codable, Sendable, Identifiable {
    var id: String
    var email: String?
    var provider: String?
    var status: String?
    var lastSyncedAt: Date?
    var health: AnalyticsAccountHealth?
    var errors: [AnalyticsAccountError]?
    var dailyUsage: AnalyticsAccountUsage?
    var warmupStatus: AnalyticsWarmupStatusInfo?
    var warmupHealth: AnalyticsWarmupHealthInfo?
    var warmupPlacement: AnalyticsPlacement?
    var inCampaign: Bool?
    /// Present only while the mailbox is out of cold rotation.
    var sendLifecycle: AnalyticsSendLifecycle?
    /// Present only while the graduation ceiling is below the mailbox's own cap.
    var coldRamp: AnalyticsColdRamp?
    /// A send safety hold: authentication, permanent, domain_auth, conflict or unknown.
    var sendRecoveryReason: String?
    var sendPause: AnalyticsSendPause?
    /// Joined from the mailbox list by the store; this endpoint does not carry them.
    var brand: MailboxBrand?
    var avatarURL: String?

    var providerLabel: String { resolvedBrand.label }

    var resolvedBrand: MailboxBrand { brand ?? MailboxBrand(provider: provider, mailHost: nil) }

    enum CodingKeys: String, CodingKey {
        case id, email, provider, status, health, errors
        case lastSyncedAt = "last_synced_at"
        case dailyUsage = "daily_usage"
        case warmupStatus = "warmup_status"
        case warmupHealth = "warmup_health"
        case warmupPlacement = "warmup_placement"
        case inCampaign = "in_campaign"
        case sendLifecycle = "send_lifecycle"
        case coldRamp = "cold_ramp"
        case sendRecoveryReason = "send_recovery_reason"
        case sendPause = "send_pause"
    }
}

struct AnalyticsSendLifecycle: Codable, Sendable {
    var state: String?
    var since: Date?
    var reason: String?
}

struct AnalyticsColdRamp: Codable, Sendable {
    var ceiling: Int?
    var mailboxCap: Int?
    var daysToFullCap: Int?
    /// A recent spam placement is pausing the climb.
    var held: Bool?

    enum CodingKeys: String, CodingKey {
        case ceiling, held
        case mailboxCap = "mailbox_cap"
        case daysToFullCap = "days_to_full_cap"
    }
}

/// Why a provider stopped this mailbox sending, as the server recorded it.
struct AnalyticsSendPause: Codable, Sendable {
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

    var reasonLabel: String {
        switch reason {
        case "rate_limited": "The provider is limiting how fast it sends"
        case "daily_limit": "The provider's daily sending limit was reached"
        case "sender_blocked": "The provider blocked this sender"
        case "retry": "A send will be retried"
        case "domain_auth": "The domain's authentication is failing"
        case "permanent": "The provider refused sending permanently"
        case "authentication": "The mailbox needs to sign in again"
        case let other?: other.isEmpty ? "Sending is paused" : other.replacingOccurrences(of: "_", with: " ").capitalized
        case nil: "Sending is paused"
        }
    }
}

struct AnalyticsAccountHealth: Codable, Sendable {
    /// "healthy" | "warning" | "error"
    var status: String?
    var score: Int?
    var issues: [String]?

    enum CodingKeys: String, CodingKey {
        case status, score, issues
    }
}

struct AnalyticsAccountError: Codable, Sendable, Identifiable {
    var id: String
    var errorCode: String?
    var severity: String?
    var title: String?
    var message: String?
    var actionRequired: String?
    var createdAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, severity, title, message
        case errorCode = "error_code"
        case actionRequired = "action_required"
        case createdAt = "created_at"
    }
}

struct AnalyticsAccountUsage: Codable, Sendable {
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
}

struct AnalyticsWarmupStatusInfo: Codable, Sendable {
    var enabled: Bool?
    var paused: Bool?
    var pausedAt: Date?
    var startedAt: Date?
    var currentVolume: Int?
    var targetVolume: Int?
    var maxVolume: Int?
    var replyRate: Int?
    var daysActive: Int?
    var rampHold: AnalyticsRampHold?
    var partnerLimit: AnalyticsPartnerLimit?
    /// Present while the newest warmup send failed and none after it was confirmed delivered.
    var sendFailure: AnalyticsWarmupSendFailure?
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
}

struct AnalyticsRampHold: Codable, Sendable {
    /// Spam placements and sends over the last 48 hours.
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

struct AnalyticsPartnerLimit: Codable, Sendable {
    var reachable: Int?
    var rampTarget: Int?

    enum CodingKeys: String, CodingKey {
        case reachable
        case rampTarget = "ramp_target"
    }
}

/// Why a warmup send failed. `kind` is mailbox_loading, provider_throttle, or empty for an ordinary failure.
struct AnalyticsWarmupSendFailure: Codable, Sendable {
    var message: String?
    var at: Date?
    var kind: String?
    var firstFailureAt: Date?

    enum CodingKeys: String, CodingKey {
        case message, at, kind
        case firstFailureAt = "first_failure_at"
    }

    static let loadingPrefix = "The sending worker has not loaded this mailbox yet"

    var isLoading: Bool { kind == "mailbox_loading" || (message ?? "").hasPrefix(Self.loadingPrefix) }
    var isThrottle: Bool { kind == "provider_throttle" }
}

/// Where verified warmup deliveries landed at the big three providers.
struct AnalyticsPlacement: Codable, Sendable {
    var windowDays: Int?
    var minSample: Int?
    var delivered: Int?
    var inbox: Int?
    var tabs: Int?
    var spam: Int?
    var inboxRate: Double?
    var band: String?
    /// Other mail hosts, shown beside the rate and never counted in it.
    var otherDelivered: Int?
    var otherInboxRate: Double?

    enum CodingKeys: String, CodingKey {
        case delivered, inbox, tabs, spam, band
        case windowDays = "window_days"
        case minSample = "min_sample"
        case inboxRate = "inbox_rate"
        case otherDelivered = "other_delivered"
        case otherInboxRate = "other_inbox_rate"
    }
}

struct AnalyticsWarmupHealthInfo: Codable, Sendable {
    /// "healthy" | "watch" | "throttled" | "quarantined" | "blocked"
    var state: String?
    var score: Double?
    var reason: String?
    var spamScore: Int?
    var blockedUntil: Date?
    var evaluatedAt: Date?
    /// premium or free.
    var poolType: String?
    /// "cloud" when Warmbly Cloud warms the mailbox and reported this standing.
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
}

// MARK: - Audit log (GET audit-logs)

struct AuditActor: Codable, Sendable {
    var id: String?
    var firstName: String?
    var lastName: String?
    var email: String?

    enum CodingKeys: String, CodingKey {
        case id, email
        case firstName = "first_name"
        case lastName = "last_name"
    }

    var displayName: String? {
        let name = [firstName, lastName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !name.isEmpty { return name }
        return email
    }
}

struct AuditLogEntry: Codable, Sendable, Identifiable {
    var id: String
    var orgID: String?
    /// Actor id, kept for backwards compat; prefer `actor`.
    var userID: String?
    /// Nil when the acting user was deleted.
    var actor: AuditActor?
    var actionDate: Date?
    var action: String?
    var entityType: String?
    var entityID: String?
    var ipAddress: String?
    var userAgent: String?
    var changes: [String: String]?
    var metadata: [String: String]?
    var timestamp: Date?

    enum CodingKeys: String, CodingKey {
        case id, actor, action, changes, metadata, timestamp
        case orgID = "org_id"
        case userID = "user_id"
        case actionDate = "action_date"
        case entityType = "entity_type"
        case entityID = "entity_id"
        case ipAddress = "ip_address"
        case userAgent = "user_agent"
    }

    var when: Date? { timestamp ?? actionDate }
}

/// `{"data": [...], "pagination": {"next_cursor", "has_more"}}` where data may be null.
struct AuditLogsPage: Codable, Sendable {
    var data: [AuditLogEntry]?
    var pagination: Pagination?
}

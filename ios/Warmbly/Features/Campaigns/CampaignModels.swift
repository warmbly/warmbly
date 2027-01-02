import Foundation

// Codable models for the Campaigns module. Field names mirror the Go json
// tags exactly (no snake_case conversion in the decoder).

// MARK: - Campaign

struct Campaign: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var userID: String?
    var name: String
    var description: String?
    var status: String?
    var stopOnReply: Bool?
    var openTracking: Bool?
    var linkTracking: Bool?
    var textOnly: Bool?
    var unsubscribeHeader: Bool?
    var riskyEmails: Bool?
    var dailyLimit: Int?
    var cc: [String]?
    var bcc: [String]?
    /// Empty follows the workspace time zone.
    var timezone: String?
    /// The zone in use either way; absent from deployments that predate it.
    var effectiveTimezone: String?
    /// "campaign" or "recipient" (each lead's clock); absent means campaign.
    var timezoneMode: String?
    /// Legacy day bitmask, Monday-indexed (bit 0 = Monday).
    var days: Int?
    var startTime: String?
    var endTime: String?
    var startDate: Date?
    var endDate: Date?
    /// Authoritative per-day windows when any day is non-empty; wire-indexed
    /// by time.Weekday (0=Sunday). Empty days arrive as JSON null.
    var scheduleWindows: [[ScheduleInterval]?]?
    var emailTags: [String]?
    var folders: [String]?
    var contactOrderBy: String?
    var contactOrderDir: String?
    var senderStrategy: String?
    var rotationMode: String?
    var rampEnabled: Bool?
    var rampStart: Int?
    var rampIncrement: Int?
    var rampCeiling: Int?
    var rampLevel: Int?
    var warmupGraduation: Bool?
    var espMatchMode: String?
    /// Rules per recipient provider; absent from deployments that predate them.
    var espRules: CampaignProviderRules?
    var maxNewLeadsPerDay: Int?
    /// Minutes a contact's first email waits after they entered the campaign.
    var entryDelayMinutes: Int?
    /// Stays active and waits for leads instead of finishing; `idleSince` is set while it waits.
    var continuous: Bool?
    var idleSince: Date?
    /// How it shares its senders with other campaigns (`SenderAllocation`); absent from deployments that predate it.
    var priority: String?
    var allocationMode: String?
    var allocationWeight: Int?
    var reservedSlots: Int?
    /// Holds each new lead until a member approves its first email.
    var reviewLeads: Bool?
    var guardrailEnabled: Bool?
    var guardrailTrippedAt: Date?
    var guardrailReason: String?
    /// Only on a single-campaign read: true once a step has been sent, when steps can no longer be reordered.
    var stepOrderLocked: Bool?
    /// Only on a single-campaign read, and left out when the social read failed: absent is unknown, never none.
    var socialAccountIDs: [String]?
    var socialMissingHandleCount: Int?
    var trackingDomain: String?
    var trackingDomainVerified: Bool?
    var lastStatusChangeAt: Date?
    var updatedAt: Date?
    var createdAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, name, description, status, timezone, days, cc, bcc, folders
        case userID = "user_id"
        case stopOnReply = "stop_on_reply"
        case openTracking = "open_tracking"
        case linkTracking = "link_tracking"
        case textOnly = "text_only"
        case unsubscribeHeader = "unsubscribe_header"
        case riskyEmails = "risky_emails"
        case dailyLimit = "daily_limit"
        case startTime = "start_time"
        case endTime = "end_time"
        case startDate = "start_date"
        case endDate = "end_date"
        case scheduleWindows = "schedule_windows"
        case effectiveTimezone = "effective_timezone"
        case timezoneMode = "timezone_mode"
        case emailTags = "email_tags"
        case contactOrderBy = "contact_order_by"
        case contactOrderDir = "contact_order_dir"
        case senderStrategy = "sender_strategy"
        case rotationMode = "rotation_mode"
        case rampEnabled = "ramp_enabled"
        case rampStart = "ramp_start"
        case rampIncrement = "ramp_increment"
        case rampCeiling = "ramp_ceiling"
        case rampLevel = "ramp_level"
        case warmupGraduation = "warmup_graduation"
        case espMatchMode = "esp_match_mode"
        case espRules = "esp_rules"
        case maxNewLeadsPerDay = "max_new_leads_per_day"
        case entryDelayMinutes = "entry_delay_minutes"
        case continuous, priority
        case idleSince = "idle_since"
        case allocationMode = "allocation_mode"
        case allocationWeight = "allocation_weight"
        case reservedSlots = "reserved_slots"
        case reviewLeads = "review_leads"
        case guardrailEnabled = "guardrail_enabled"
        case guardrailTrippedAt = "guardrail_tripped_at"
        case guardrailReason = "guardrail_reason"
        case stepOrderLocked = "step_order_locked"
        case socialAccountIDs = "social_account_ids"
        case socialMissingHandleCount = "social_missing_handle_count"
        case trackingDomain = "tracking_domain"
        case trackingDomainVerified = "tracking_domain_verified"
        case lastStatusChangeAt = "last_status_change_at"
        case updatedAt = "updated_at"
        case createdAt = "created_at"
    }
}

/// One sending window in minutes since local midnight.
struct ScheduleInterval: Codable, Hashable, Sendable {
    var start: Int
    var end: Int
}

/// `GET /campaigns` envelope; `data` can be JSON null on empty result sets.
struct CampaignListPage: Codable, Sendable {
    var data: [Campaign]?
    var pagination: Pagination?
}

/// `GET /campaigns-overview` — status-bucket and per-folder counts that
/// drive the campaigns browser sidebar.
struct CampaignsOverview: Codable, Sendable {
    var total: Int?
    var active: Int?
    var paused: Int?
    var draft: Int?
    var completed: Int?
    var folders: [CampaignFolderCount]?
}

struct CampaignFolderCount: Codable, Sendable {
    var folderID: String
    var total: Int?

    enum CodingKeys: String, CodingKey {
        case folderID = "folder_id"
        case total
    }
}

/// Partial `PATCH /campaigns/:id` body. Synthesized Encodable omits nil
/// fields, so each call sends only what it means to change.
struct CampaignUpdateBody: Encodable {
    var name: String? = nil
    var description: String? = nil
    var dailyLimit: Int? = nil
    var stopOnReply: Bool? = nil
    var openTracking: Bool? = nil
    var linkTracking: Bool? = nil
    var textOnly: Bool? = nil
    var unsubscribeHeader: Bool? = nil
    var riskyEmails: Bool? = nil
    var timezone: String? = nil
    var scheduleWindows: [[ScheduleInterval]]? = nil
    var senderStrategy: String? = nil
    var rotationMode: String? = nil
    var espMatchMode: String? = nil
    /// Replaces every rule; an empty set clears them.
    var espRules: CampaignProviderRules? = nil
    var maxNewLeadsPerDay: Int? = nil
    var entryDelayMinutes: Int? = nil
    var rampEnabled: Bool? = nil
    var rampStart: Int? = nil
    var rampIncrement: Int? = nil
    var rampCeiling: Int? = nil
    var warmupGraduation: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case name, description, timezone
        case dailyLimit = "daily_limit"
        case stopOnReply = "stop_on_reply"
        case openTracking = "open_tracking"
        case linkTracking = "link_tracking"
        case textOnly = "text_only"
        case unsubscribeHeader = "unsubscribe_header"
        case riskyEmails = "risky_emails"
        case scheduleWindows = "schedule_windows"
        case senderStrategy = "sender_strategy"
        case rotationMode = "rotation_mode"
        case espMatchMode = "esp_match_mode"
        case espRules = "esp_rules"
        case maxNewLeadsPerDay = "max_new_leads_per_day"
        case entryDelayMinutes = "entry_delay_minutes"
        case rampEnabled = "ramp_enabled"
        case rampStart = "ramp_start"
        case rampIncrement = "ramp_increment"
        case rampCeiling = "ramp_ceiling"
        case warmupGraduation = "warmup_graduation"
    }
}

/// `POST /campaigns/:id/start|stop` -> `{"status": "started" | "stopped"}`.
struct CampaignActionResponse: Codable, Sendable {
    var status: String?
    /// A start answered that the campaign is active but has nothing to send yet.
    var waitingForLeads: Bool?

    enum CodingKeys: String, CodingKey {
        case status
        case waitingForLeads = "waiting_for_leads"
    }
}

// MARK: - Schedule

/// One shared daily window, used for compact schedule summaries.
struct CampaignSimpleSchedule: Equatable {
    /// Monday-first day indices (0 = Monday .. 6 = Sunday).
    var days: Set<Int>
    var startMinutes: Int
    var endMinutes: Int

    /// Wire shape for `schedule_windows`: 7 arrays indexed 0=Sun..6=Sat.
    var wireWindows: [[ScheduleInterval]] {
        var wire: [[ScheduleInterval]] = Array(repeating: [], count: 7)
        for day in days {
            wire[(day + 1) % 7] = [ScheduleInterval(start: startMinutes, end: endMinutes)]
        }
        return wire
    }

    static let dayLetters = ["M", "T", "W", "T", "F", "S", "S"]
    static let dayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    static func minutesLabel(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    var daysLabel: String {
        if days.count == 7 { return "Every day" }
        if days == Set(0...4) { return "Weekdays" }
        if days == Set([5, 6]) { return "Weekends" }
        if days.count > 3 { return "\(days.count) days" }
        return days.sorted().map { Self.dayNames[$0].prefix(3) }.joined(separator: " ")
    }

    var summary: String {
        "\(daysLabel) · \(Self.minutesLabel(startMinutes))–\(Self.minutesLabel(endMinutes))"
    }
}

extension Campaign {
    /// Per-day windows with wire nulls normalized to empty arrays.
    var windows: [[ScheduleInterval]] {
        let raw = (scheduleWindows ?? []).map { $0 ?? [] }
        return raw.count == 7 ? raw : Array(repeating: [], count: 7)
    }

    /// Seed the drag board in DISPLAY order (Monday = 0). Prefers the wire
    /// windows (Sun-indexed); otherwise derives one window per active legacy
    /// day. Matches the web editor's `seedWindows`.
    func seedDisplayWindows() -> [[ScheduleInterval]] {
        let wire = windows
        if wire.contains(where: { !$0.isEmpty }) {
            return (0..<7).map { wire[($0 + 1) % 7] }
        }
        guard let start = Self.minutes(from: startTime),
              let end = Self.minutes(from: endTime), end > start else {
            return Array(repeating: [], count: 7)
        }
        let mask = days ?? 0
        return (0..<7).map { mask & (1 << $0) != 0 ? [ScheduleInterval(start: start, end: end)] : [] }
    }

    /// DISPLAY order (Mon=0) back to the wire `schedule_windows` shape (Sun=0).
    static func wireWindows(fromDisplay display: [[ScheduleInterval]]) -> [[ScheduleInterval]] {
        var wire = Array(repeating: [ScheduleInterval](), count: 7)
        for i in 0..<7 where i < display.count { wire[(i + 1) % 7] = display[i] }
        return wire
    }

    var hasCustomWindows: Bool {
        windows.contains { !$0.isEmpty } && simpleSchedule == nil
    }

    private static func minutes(from raw: String?) -> Int? {
        guard let raw, raw.count >= 5 else { return nil }
        let parts = raw.prefix(5).split(separator: ":")
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]) else { return nil }
        return h * 60 + m
    }

    /// nil when the schedule can't be expressed as one shared daily window.
    var simpleSchedule: CampaignSimpleSchedule? {
        let wire = windows
        if wire.contains(where: { !$0.isEmpty }) {
            var days = Set<Int>()
            var shared: ScheduleInterval?
            for (weekday, intervals) in wire.enumerated() where !intervals.isEmpty {
                guard intervals.count == 1 else { return nil }
                if let shared, shared != intervals[0] { return nil }
                shared = intervals[0]
                days.insert((weekday + 6) % 7)
            }
            guard let shared else { return nil }
            return CampaignSimpleSchedule(days: days, startMinutes: shared.start, endMinutes: shared.end)
        }
        // Legacy fields: Monday-indexed bitmask + one window.
        guard let start = Self.minutes(from: startTime),
              let end = Self.minutes(from: endTime), end > start else { return nil }
        let mask = days ?? 0
        let active = Set((0..<7).filter { mask & (1 << $0) != 0 })
        guard !active.isEmpty else { return nil }
        return CampaignSimpleSchedule(days: active, startMinutes: start, endMinutes: end)
    }

    var scheduleSummary: String {
        if let simple = simpleSchedule { return simple.summary }
        let activeDays = windows.filter { !$0.isEmpty }.count
        if activeDays > 0 {
            return "Custom · \(activeDays) day\(activeDays == 1 ? "" : "s")"
        }
        return "Not set"
    }
}

// MARK: - Status display

/// Display mapping per the design contract: active = emerald "running",
/// completed = emerald "finished", paused* = amber with reason, draft = slate.
struct CampaignStatusInfo {
    let label: String
    let tone: Tone
    let isLive: Bool

    static func from(_ status: String?) -> CampaignStatusInfo {
        switch status {
        case "active":
            CampaignStatusInfo(label: "running", tone: .emerald, isLive: true)
        case "completed":
            CampaignStatusInfo(label: "finished", tone: .sky, isLive: false)
        case "paused":
            CampaignStatusInfo(label: "paused", tone: .amber, isLive: false)
        case "paused_no_accounts":
            CampaignStatusInfo(label: "no accounts", tone: .amber, isLive: false)
        case "paused_trial_expired":
            CampaignStatusInfo(label: "trial expired", tone: .amber, isLive: false)
        case "paused_guardrail":
            CampaignStatusInfo(label: "auto-paused", tone: .rose, isLive: false)
        case "paused_undeliverable":
            CampaignStatusInfo(label: "needs verification", tone: .amber, isLive: false)
        default:
            if status?.hasPrefix("paused") == true {
                CampaignStatusInfo(label: "paused", tone: .amber, isLive: false)
            } else {
                CampaignStatusInfo(label: "draft", tone: .slate, isLive: false)
            }
        }
    }
}

enum CampaignStatusBucket {
    case running, paused, finished, draft
}

extension Campaign {
    var statusInfo: CampaignStatusInfo { .from(status) }

    var statusBucket: CampaignStatusBucket {
        switch status {
        case "active": return .running
        case "completed": return .finished
        default: return status?.hasPrefix("paused") == true ? .paused : .draft
        }
    }

    /// The statuses the server starts from (campaignService.StartCampaign); a finished campaign restarts and waits for leads.
    var canStart: Bool {
        switch status {
        case "draft", "paused", "paused_no_accounts", "paused_guardrail", "paused_undeliverable", "completed": return true
        default: return false
        }
    }

    /// Active with nothing left to send: still running, waiting for leads.
    var isIdle: Bool { status == "active" && idleSince != nil }

    /// Only a single-campaign read says; a list row reads as unlocked and the server decides.
    var stepOrderIsLocked: Bool { stepOrderLocked == true }

    /// Why steps can't be reordered, mirroring `step_order_started`, `step_order_campaign_active` and `step_order_branched`; nil when allowed.
    func reorderBlock(_ steps: [CampaignStep]) -> String? {
        if stepOrderIsLocked {
            return "This campaign has already sent, so moving steps would change what contacts partway through receive next. Duplicate the campaign to send them in another order."
        }
        if status == "active" {
            return "This campaign is running. Pause it to reorder its steps, then start it again."
        }
        if !Self.runsStraight(steps) {
            return "Steps can only be moved in a sequence that runs straight through, with no conditions and every step connected in order. Edit the connections on each step instead."
        }
        return nil
    }

    /// Every step but the last has one unconditional connection to the next; the last has none (sequence.linearChain).
    static func runsStraight(_ steps: [CampaignStep]) -> Bool {
        let ordered = steps.sorted { ($0.position ?? 0) < ($1.position ?? 0) }
        if ordered.contains(where: \.routingUnreadable) { return false }
        for (index, step) in ordered.enumerated() {
            let branches = step.branches
            if index == ordered.count - 1 {
                if branches.contains(where: { !($0.conditions ?? []).isEmpty || $0.targetStepID != nil }) { return false }
                continue
            }
            guard branches.count == 1, let branch = branches.first, (branch.conditions ?? []).isEmpty,
                  branch.targetStepID == ordered[index + 1].id else { return false }
        }
        return true
    }

    /// Why the campaign is not sending, from the server's own fields, or nil when nothing explains it.
    var holdReason: String? {
        switch status {
        case "paused_guardrail":
            let reason = (guardrailReason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let when = guardrailTrippedAt.map { " " + WFormat.relative($0) } ?? ""
            return reason.isEmpty
                ? "Auto-paused\(when) by its guardrails. Review the numbers, then start it again."
                : "Auto-paused\(when): \(reason). Review it, then start it again."
        case "paused_no_accounts":
            return "Paused because no sending mailbox is available. Connect or re-enable a mailbox, then start it again."
        case "paused_undeliverable":
            return "Paused until the list is verified, because too many addresses look undeliverable."
        case "paused_trial_expired":
            return "Paused because the trial ended. Sending resumes once the workspace has a plan."
        default:
            if status == "active", let idle = idleSince {
                return "Running with no lead left to send since \(WFormat.relative(idle)). New leads go out as they arrive."
            }
            return nil
        }
    }

    var canPause: Bool { status == "active" }
}

// MARK: - Steps (sequences)

struct CampaignStep: Codable, Identifiable, Sendable {
    var id: String
    var name: String?
    var subject: String?
    var bodyPlain: String?
    var bodyHTML: String?
    var waitAfter: Int?
    var position: Int?
    var kind: String?
    var bodySync: Bool?
    var bodyCode: Bool?
    var threadReply: Bool?
    var conditions: StepBranchConditions?
    var action: StepActionConfig?
    /// Canvas coordinates saved by PATCH /campaigns/:id/step-layout; both zero means never placed.
    var x: Double?
    var y: Double?
    var updatedAt: Date?
    var createdAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, name, subject, kind, conditions, action, x, y
        case bodySync = "body_sync"
        case bodyCode = "body_code"
        case threadReply = "thread_reply"
        case bodyPlain = "body_plain"
        case bodyHTML = "body_html"
        case waitAfter = "wait_after"
        case position
        case updatedAt = "updated_at"
        case createdAt = "created_at"
    }

    /// Older rows persist an empty kind; treat it as the email default.
    var stepKind: String {
        if let kind, !kind.isEmpty { return kind }
        return "email"
    }

    var isEmail: Bool { stepKind == "email" }

    var branches: [StepBranch] { conditions?.branches ?? [] }

    /// Saved routing this build cannot read; it is shown as unknown and never written over.
    var routingUnreadable: Bool { conditions?.unreadable == true }

    /// The saved routing object verbatim; legacy null reads as an empty tree, an unreadable one as nil.
    var storedRouting: WorkspaceDocument? {
        guard let conditions else { return [:] }
        return conditions.unreadable ? nil : conditions.stored.record
    }

    /// Plaintext preview: body_plain first, else tags stripped from body_html.
    var bodyPreview: String {
        let raw: String
        if let plain = bodyPlain, !plain.isEmpty {
            raw = plain
        } else if let html = bodyHTML, !html.isEmpty {
            raw = html
                .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
        } else {
            return ""
        }
        return raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// The per-step branching tree (sequences.conditions jsonb). Branches are
/// evaluated in order; the first branch whose conditions all match routes the
/// contact. Without a matching target, the route ends.
struct StepBranchConditions: Codable, Sendable {
    var branches: [StepBranch]?
    /// The stored routing exactly as read, keys this build does not model included.
    let stored: WorkspaceValue
    /// The stored value is not a routing tree this build can read, so it is never saved over or read as no routes.
    let unreadable: Bool

    private enum CodingKeys: String, CodingKey { case branches }

    init(from decoder: Decoder) throws {
        stored = try WorkspaceValue(from: decoder)
        switch stored {
        case .null:
            branches = nil
            unreadable = false
        case .object(let tree) where tree["branches"] == nil || tree["branches"] == .null:
            branches = nil
            unreadable = false
        case .object:
            branches = try? decoder.container(keyedBy: CodingKeys.self).decode([StepBranch].self, forKey: .branches)
            unreadable = branches == nil
        default:
            branches = nil
            unreadable = true
        }
    }

    func encode(to encoder: Encoder) throws { try stored.encode(to: encoder) }
}

struct StepBranch: Codable, Sendable {
    var branchID: String?
    var targetStepID: String?
    var conditions: [StepBranchCondition]?
    var instant: Bool?

    enum CodingKeys: String, CodingKey {
        case branchID = "branch_id"
        case targetStepID = "target_step_id"
        case conditions, instant
    }
}

struct StepBranchCondition: Codable, Sendable {
    var field: String?
    var op: String?
    var rawValue: WorkspaceValue?
    var value: Int? { Int(rawValue?.text ?? "") }
    var channel: String?
    var label: String?

    enum CodingKeys: String, CodingKey {
        case field, label, channel
        case rawValue = "value"
        case op = "operator"
    }
}

/// Preserve the complete action when editing one field of a provider-specific node.
struct StepActionConfig: Codable, Sendable {
    let data: WorkspaceDocument
    var type: String? { data["type"]?.text }
    var waitMinutes: Int? { Int(data.text("wait_minutes")) }
    var taskTitle: String? { data["task_title"]?.text }
    var dealName: String? { data["deal_name"]?.text }
    var eventName: String? { data["event_name"]?.text }

    init(from decoder: Decoder) throws { data = try WorkspaceDocument(from: decoder) }
    func encode(to encoder: Encoder) throws { try data.encode(to: encoder) }
}

// MARK: - Senders

struct CampaignSender: Codable, Identifiable, Sendable {
    var emailAccountID: String
    var weight: Int?
    var lastSentAt: Date?
    var enabled: Bool?

    var id: String { emailAccountID }

    enum CodingKeys: String, CodingKey {
        case emailAccountID = "email_account_id"
        case weight, enabled
        case lastSentAt = "last_sent_at"
    }
}

struct CampaignSendersPage: Codable, Sendable {
    var data: [CampaignSender]?
}

/// Minimal slice of `GET /emails` rows, used only to resolve sender
/// account ids to addresses. The full mailbox model belongs to Accounts.
struct CampaignSenderAccount: Codable, Identifiable, Sendable {
    var id: String
    var email: String?
    var provider: String?
    var status: String?
    /// Who hosts it (google_workspace, zoho, ...), once detected.
    var mailHost: String?
    var tags: [String]?

    enum CodingKeys: String, CodingKey {
        case id, email, provider, status, tags
        case mailHost = "mail_host"
    }
}

struct CampaignSenderAccountsPage: Codable, Sendable {
    var data: [CampaignSenderAccount]?
    var pagination: Pagination?
}

// MARK: - Analytics

struct CampaignAnalytics: Codable, Sendable {
    var campaignID: String?
    var name: String?
    var status: String?
    var summary: CampaignAnalyticsSummary?
    var steps: [CampaignAnalyticsStep]?
    /// The campaign's social steps over all time; absent when it ran none or the caller can't read social.
    var social: CampaignSocialStats?
    /// The UTC days the figures cover: the period asked for, or all time resolved by the server.
    var dateRange: CampaignAnalyticsDateRange?
    /// Where and on what people opened and clicked; nil when the server left it out of this answer.
    var engagement: CampaignEngagementBreakdown?

    enum CodingKeys: String, CodingKey {
        case campaignID = "campaign_id"
        case dateRange = "date_range"
        case name, status, summary, steps, social, engagement
    }
}

/// `models.DateRange` as whole UTC days, kept as text so an older server's zero timestamps don't fail the whole answer.
struct CampaignAnalyticsDateRange: Codable, Sendable {
    var from: String?
    var to: String?

    /// The window both ends name, or nil when either is missing, malformed, a zero value or reversed.
    var window: CampaignTrendWindow? {
        guard let from = Self.day(from), let to = Self.day(to), from <= to else { return nil }
        return CampaignTrendWindow(from: from, to: to)
    }

    private static func day(_ raw: String?) -> Date? {
        guard let raw, let date = CampaignDay.parse(raw.prefix(10)) else { return nil }
        // Go's zero time and anything before the product existed is not a real day.
        return CampaignDay.utc.component(.year, from: date) >= 2000 ? date : nil
    }
}

/// Human opens and clicks by country, client and device; a null list is empty, while a nil breakdown means not reported.
struct CampaignEngagementBreakdown: Codable, Sendable {
    var countries: [CampaignEngagementBucket]?
    var clients: [CampaignEngagementBucket]?
    var devices: [CampaignEngagementBucket]?
    /// Device and app or webmail together; preferred over `devices` when present.
    var surfaces: [CampaignEngagementBucket]?
}

/// One slice: distinct contacts who opened and clicked from it. The empty key is unknown.
struct CampaignEngagementBucket: Codable, Hashable, Sendable {
    var key: String?
    var opens: Int?
    var clicks: Int?
}

/// `models.SocialCampaignStats`.
struct CampaignSocialStats: Codable, Sendable {
    var invitesSent: Int?
    var invitesAccepted: Int?
    var acceptanceRate: Double?
    var messagesSent: Int?
    var inmailsSent: Int?
    var voiceNotesSent: Int?
    var replies: Int?
    var byChannel: [String: CampaignSocialChannelStats]?

    enum CodingKeys: String, CodingKey {
        case invitesSent = "invites_sent"
        case invitesAccepted = "invites_accepted"
        case acceptanceRate = "acceptance_rate"
        case messagesSent = "messages_sent"
        case inmailsSent = "inmails_sent"
        case voiceNotesSent = "voice_notes_sent"
        case replies
        case byChannel = "by_channel"
    }
}

struct CampaignSocialChannelStats: Codable, Sendable {
    var actionsSent: Int?
    var replies: Int?

    enum CodingKeys: String, CodingKey {
        case actionsSent = "actions_sent"
        case replies
    }
}

struct CampaignAnalyticsSummary: Codable, Sendable {
    var totalContacts: Int?
    var emailsSent: Int?
    var emailsPending: Int?
    var uniqueOpens: Int?
    var machineOpens: Int?
    var uniqueClicks: Int?
    /// Contacts whose only clicks came from automated fetchers; not part of `uniqueClicks`.
    var machineClicks: Int?
    var openTrackedSent: Int?
    var clickTrackedSent: Int?
    var replies: Int?
    /// Replies recorded by hand, and leads who answered either way; nil from a server that doesn't count them.
    var externalReplies: Int?
    var totalResponses: Int?
    var positiveReplies: Int?
    var interestedLeads: Int?
    var bounces: Int?
    var unsubscribes: Int?
    var replyBreakdown: CampaignReplyBreakdown?
    var openRate: Double?
    var clickRate: Double?
    var replyRate: Double?
    var positiveReplyRate: Double?
    var bounceRate: Double?

    enum CodingKeys: String, CodingKey {
        case totalContacts = "total_contacts"
        case emailsSent = "emails_sent"
        case emailsPending = "emails_pending"
        case uniqueOpens = "unique_opens"
        case machineOpens = "machine_opens"
        case uniqueClicks = "unique_clicks"
        case machineClicks = "machine_clicks"
        case openTrackedSent = "open_tracked_sent"
        case clickTrackedSent = "click_tracked_sent"
        case replies, bounces, unsubscribes
        case externalReplies = "external_replies"
        case totalResponses = "total_responses"
        case positiveReplies = "positive_replies"
        case interestedLeads = "interested_leads"
        case replyBreakdown = "reply_breakdown"
        case openRate = "open_rate"
        case clickRate = "click_rate"
        case replyRate = "reply_rate"
        case positiveReplyRate = "positive_reply_rate"
        case bounceRate = "bounce_rate"
    }
}

/// Replies by classification; the human classes plus unclassified add up to
/// `replies`, and the automated ones are not part of it.
struct CampaignReplyBreakdown: Codable, Sendable {
    var positive: Int?
    var neutral: Int?
    var negative: Int?
    var unsubscribe: Int?
    var unclassified: Int?
    var outOfOffice: Int?
    var autoReply: Int?

    enum CodingKeys: String, CodingKey {
        case positive, neutral, negative, unsubscribe, unclassified
        case outOfOffice = "out_of_office"
        case autoReply = "auto_reply"
    }
}

struct CampaignAnalyticsStep: Codable, Identifiable, Sendable {
    var stepID: String?
    var name: String?
    var position: Int?
    var emailsSent: Int?
    var opens: Int?
    var clicks: Int?
    var replies: Int?
    var positiveReplies: Int?
    var bounces: Int?
    /// Subset of `opens` from automated fetchers; human opens are the difference.
    var machineOpens: Int?
    /// Contacts whose only clicks on this step were automated; not part of `clicks`.
    var machineClicks: Int?
    var openTrackedSent: Int?
    var clickTrackedSent: Int?
    var openRate: Double?
    var clickRate: Double?
    var replyRate: Double?
    var positiveReplyRate: Double?
    var bounceRate: Double?

    var id: String { stepID ?? String(position ?? 0) }

    enum CodingKeys: String, CodingKey {
        case stepID = "step_id"
        case name, position, opens, clicks, replies, bounces
        case emailsSent = "emails_sent"
        case positiveReplies = "positive_replies"
        case machineOpens = "machine_opens"
        case machineClicks = "machine_clicks"
        case openTrackedSent = "open_tracked_sent"
        case clickTrackedSent = "click_tracked_sent"
        case openRate = "open_rate"
        case clickRate = "click_rate"
        case replyRate = "reply_rate"
        case positiveReplyRate = "positive_reply_rate"
        case bounceRate = "bounce_rate"
    }
}

struct CampaignDailyStat: Codable, Hashable, Sendable {
    var date: String?
    var sent: Int?
    var opens: Int?
    var clicks: Int?
    var replies: Int?
    var positiveReplies: Int?

    enum CodingKeys: String, CodingKey {
        case date, sent, opens, clicks, replies
        case positiveReplies = "positive_replies"
    }
}

struct CampaignDailyPage: Codable, Sendable {
    var data: [CampaignDailyStat]?
}

/// `GET /analytics/campaigns/compare` row (restricted members see only theirs); opens and clicks are % of tracked sends, replies and bounces of all.
struct CampaignComparisonItem: Codable, Sendable {
    var campaignID: String?
    var name: String?
    var status: String?
    var emailsSent: Int?
    /// Sends that carried an open pixel and tracked links; absent from servers that predate them.
    var openTrackedSent: Int?
    var clickTrackedSent: Int?
    var openRate: Double?
    var clickRate: Double?
    var replyRate: Double?
    var bounceRate: Double?

    enum CodingKeys: String, CodingKey {
        case campaignID = "campaign_id"
        case name, status
        case emailsSent = "emails_sent"
        case openTrackedSent = "open_tracked_sent"
        case clickTrackedSent = "click_tracked_sent"
        case openRate = "open_rate"
        case clickRate = "click_rate"
        case replyRate = "reply_rate"
        case bounceRate = "bounce_rate"
    }
}

struct CampaignComparisonResult: Codable, Sendable {
    var campaigns: [CampaignComparisonItem]?
}

/// A campaign row's results as the compare endpoint reported them. A nil rate is unknown and never shown as zero.
struct CampaignRowStats: Sendable, Equatable {
    var sent: Int
    /// Percent of the sends that carried an open pixel; nil when none did or nothing was sent.
    var openRate: Double?
    /// Sends that carried an open pixel; nil from a server that doesn't report it.
    var openTracked: Int?
    /// Percent of all sends; nil when nothing was sent.
    var replyRate: Double?

    init(_ item: CampaignComparisonItem) {
        let sent = max(item.emailsSent ?? 0, 0)
        self.sent = sent
        openTracked = item.openTrackedSent
        // An older server's rate stands as it is; a newer one with no tracked sends has no open rate.
        let tracked = item.openTrackedSent ?? sent
        openRate = sent > 0 && tracked > 0 ? item.openRate : nil
        replyRate = sent > 0 ? item.replyRate : nil
    }

    /// Only some sends were tracked, so the open rate covers `openTracked` of them.
    var partiallyTracked: Bool {
        guard let openTracked else { return false }
        return openTracked > 0 && openTracked < sent
    }
}

// MARK: - Leads (contacts filtered to one campaign)

struct CampaignLead: Codable, Identifiable, Sendable {
    var id: String
    var firstName: String?
    var lastName: String?
    var email: String?
    var company: String?
    var subscribed: Bool?
    var verificationStatus: String?
    var progress: CampaignLeadProgress?
    var createdAt: Date?
    var phone: String?
    /// The inbox host detected for the address ("google", "microsoft", ...), when known.
    var mailHost: String?
    var updatedAt: Date?
    var customFields: [String: String]?

    enum CodingKeys: String, CodingKey {
        case id, email, company, subscribed, phone
        case mailHost = "mail_host"
        case updatedAt = "updated_at"
        case customFields = "custom_fields"
        case firstName = "first_name"
        case lastName = "last_name"
        case verificationStatus = "verification_status"
        case progress = "campaign_lead"
        case createdAt = "created_at"
    }

    var displayName: String {
        let name = [firstName, lastName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return name.isEmpty ? (email ?? "Unknown") : name
    }

    var hasName: Bool {
        !(firstName ?? "").isEmpty || !(lastName ?? "").isEmpty
    }
}

extension CampaignLead: Hashable {
    // Identity by id: enough for navigation and list diffing; the row re-renders
    // from the value when the list reloads.
    static func == (lhs: CampaignLead, rhs: CampaignLead) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct CampaignLeadProgress: Codable, Sendable {
    var status: String?
    var sent: Int?
    var opened: Int?
    var clicked: Int?
    var replied: Int?
    var bounced: Int?
    var lastActivityAt: Date?
    var currentStep: String?
    /// The mailbox every step of this lead's sequence sends from, fixed at its first send.
    var sender: String?
    /// The worker's reason for the last failed send, set only when status is "failed".
    var failureReason: String?
    /// A reply a teammate recorded by hand.
    var externalReply: ExternalReply?

    enum CodingKeys: String, CodingKey {
        case status, sent, opened, clicked, replied, bounced, sender
        case externalReply = "external_reply"
        case lastActivityAt = "last_activity_at"
        case currentStep = "current_step"
        case failureReason = "failure_reason"
    }

    /// Lead status pills: pending = queued slate, active = processing sky,
    /// replied = emerald, bounced = rose, unsubscribed = slate.
    var statusLabel: String {
        switch status {
        case "active": return "processing"
        case "replied": return "replied"
        case "bounced": return "bounced"
        case "unsubscribed": return "unsubscribed"
        case "completed": return "completed"
        case "failed": return "failed"
        case "skipped": return "skipped"
        default: return "queued"
        }
    }

    var statusTone: Tone {
        switch status {
        case "active": return .sky
        case "replied": return .emerald
        case "bounced", "failed": return .rose
        default: return .slate
        }
    }
}

struct CampaignLeadsPage: Codable, Sendable {
    var data: [CampaignLead]?
    var pagination: Pagination?
    /// Per-status lead totals for the scope chips (first page, single campaign).
    var leadCounts: CampaignLeadCounts?

    enum CodingKeys: String, CodingKey {
        case data, pagination
        case leadCounts = "lead_counts"
    }
}

/// Per-status lead totals within one campaign (`lead_counts` block).
struct CampaignLeadCounts: Codable, Sendable {
    var total: Int?
    var queued: Int?
    var processing: Int?
    var completed: Int?
    var replied: Int?
    var bounced: Int?
    var failed: Int?
    var unsubscribed: Int?
    var paused: Int?
    var undeliverable: Int?
    /// Left out by a provider rule.
    var skipped: Int?
    var contacted: Int?
    var providers: CampaignLeadProviders?

    /// Leads whose flow has ended: every step sent, or stopped by a reply,
    /// bounce, unsubscribe, failure, a refused address or a provider rule.
    var finished: Int {
        [completed, replied, bounced, unsubscribed, failed, undeliverable, skipped].compactMap { $0 }.reduce(0, +)
    }

    /// Share of leads finished, 0...1; nil with no leads.
    var progress: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, Double(finished) / Double(total))
    }
}

/// How the campaigns list is ordered (client-side, like the web).
enum CampaignSort: String, CaseIterable, Identifiable {
    case newest, oldest, name

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newest: "Newest first"
        case .oldest: "Oldest first"
        case .name: "Name (A–Z)"
        }
    }
}

/// The Leads browser's status scopes, mirroring the contacts browse scopes but
/// scoped inside one campaign. Each maps to the server's `lead_status` filter
/// (nil for "All"), and reads its live total from `CampaignLeadCounts`.
enum CampaignLeadScope: String, CaseIterable, Identifiable, Hashable {
    case all, processing, replied, bounced, queued, unsubscribed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All"
        case .processing: "Processing"
        case .replied: "Replied"
        case .bounced: "Bounced"
        case .queued: "Queued"
        case .unsubscribed: "Unsubscribed"
        }
    }

    /// The wire `lead_status` value; nil means no status filter (All).
    var leadStatus: String? {
        switch self {
        case .all: nil
        case .processing: "active"
        case .replied: "replied"
        case .bounced: "bounced"
        case .queued: "pending"
        case .unsubscribed: "unsubscribed"
        }
    }

    var icon: String {
        switch self {
        case .all: "person.2.fill"
        case .processing: "paperplane.fill"
        case .replied: "arrowshape.turn.up.left.fill"
        case .bounced: "exclamationmark.arrow.circlepath"
        case .queued: "hourglass"
        case .unsubscribed: "bell.slash.fill"
        }
    }

    var tone: Tone {
        switch self {
        case .all: .sky
        case .processing: .sky
        case .replied: .emerald
        case .bounced: .rose
        case .queued: .slate
        case .unsubscribed: .slate
        }
    }

    func count(_ counts: CampaignLeadCounts?) -> Int {
        guard let counts else { return 0 }
        switch self {
        case .all: return counts.total ?? 0
        case .processing: return counts.processing ?? 0
        case .replied: return counts.replied ?? 0
        case .bounced: return counts.bounced ?? 0
        case .queued: return counts.queued ?? 0
        case .unsubscribed: return counts.unsubscribed ?? 0
        }
    }
}

extension CampaignLeadProgress {
    /// The engagement funnel shown in the lead detail, in order.
    var funnel: [(label: String, value: Int, tone: Tone)] {
        [
            ("Sent", sent ?? 0, .sky),
            ("Opened", opened ?? 0, .indigo),
            ("Clicked", clicked ?? 0, .amber),
            ("Replied", replied ?? 0, .emerald),
        ]
    }
}

// MARK: - Errors and dates

enum CampaignActionError: LocalizedError {
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case let .notFound(message): return message
        }
    }
}

enum CampaignDates {
    /// `YYYY-MM-DD` for analytics query params and daily-stat parsing.
    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func param(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    static func day(from raw: String?) -> Date? {
        guard let raw else { return nil }
        return dayFormatter.date(from: raw)
    }

    /// An RFC 3339 timestamp from the API, with or without fractional seconds.
    static func instant(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return (try? Date(raw, strategy: .iso8601))
            ?? (try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

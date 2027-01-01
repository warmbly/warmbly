import Foundation

// Wire models for the per-mailbox management routes the detail screen reads beside the row.

// MARK: - Sync (GET/PUT /emails/:id/sync)

struct MailboxSyncStatus: Codable, Sendable {
    var state: MailboxSyncState?
    var policy: MailboxSyncPolicy?
    var skipFolders: [String]?
    /// What the worker last listed, INBOX first. Empty for Gmail and Outlook.
    var folders: [MailboxSyncFolder]?

    enum CodingKeys: String, CodingKey {
        case state, policy, folders
        case skipFolders = "skip_folders"
    }
}

struct MailboxSyncState: Codable, Sendable {
    /// "pending", "running" or "complete".
    var backfillStatus: String?
    var backfillSynced: Int?
    var backfillSince: Date?
    var backfillStartedAt: Date?
    var backfillCompletedAt: Date?
    var throttledUntil: Date?
    /// "burst", "hourly", "daily", "org_daily" or "priority_daily".
    var throttleReason: String?
    var deferred: Int?
    var foldersSkippedCap: Int?
    var foldersSkippedConflict: Int?
    var lastSyncedAt: Date?
    /// Only whether a Google recovery is running; the cursor itself is never kept.
    var backfillCursor: MailboxSyncCursorFlags?

    enum CodingKeys: String, CodingKey {
        case deferred
        case backfillCursor = "backfill_cursor"
        case backfillStatus = "backfill_status"
        case backfillSynced = "backfill_synced"
        case backfillSince = "backfill_since"
        case backfillStartedAt = "backfill_started_at"
        case backfillCompletedAt = "backfill_completed_at"
        case throttledUntil = "throttled_until"
        case throttleReason = "throttle_reason"
        case foldersSkippedCap = "folders_skipped_cap"
        case foldersSkippedConflict = "folders_skipped_conflict"
        case lastSyncedAt = "last_synced_at"
    }

    var backfillLabel: String {
        switch backfillStatus {
        case "complete": "History imported"
        case "running": "Importing history"
        default: "Waiting to import"
        }
    }

    var throttleLabel: String? {
        guard let until = throttledUntil, until > .now else { return nil }
        let why: String = switch throttleReason {
        case "burst": "a burst of new mail"
        case "hourly": "the hourly sync budget"
        case "daily": "the daily sync budget"
        case "org_daily": "the workspace's daily sync budget"
        case "priority_daily": "the daily budget for conversation mail"
        default: "the sync budget"
        }
        return "Holding new mail for \(why) until \(until.formatted(date: .omitted, time: .shortened))."
    }

    /// Why fair use is holding mail, as the web card words it; nil for a reason this build doesn't know.
    var throttleReasonText: String? {
        switch throttleReason {
        case "burst": "a lot of mail arrived at once"
        case "hourly": "the hourly limit for this mailbox was reached"
        case "daily": "the daily limit for this mailbox was reached"
        case "org_daily": "the workspace's daily limit was reached"
        case "priority_daily": "the daily limit for replies was reached"
        default: nil
        }
    }
}

extension MailboxSyncStatus {
    /// Answered without state or policy: the server sent nothing to read.
    var isEmpty: Bool { state == nil && policy == nil && folders == nil && skipFolders == nil }

    /// Listed folders the owner may skip: ordinary ones (filed under inbox) other than INBOX, as `imap.SkipsFolder` allows.
    var skippableFolders: [String] {
        (folders ?? []).filter { $0.folder == "inbox" && $0.name.uppercased() != "INBOX" }.map(\.name)
    }
}

/// The skip list rules `imap.NormalizeSkipFolders` applies, checked before a save.
enum MailboxSkipFolderRules {
    static let maxFolders = 50
    static let maxNameLength = 255

    /// Why a typed name would be refused, or nil when it may be added.
    static func problem(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "Type the folder name as your mail server lists it." }
        if name.count > maxNameLength { return "Folder names can be at most \(maxNameLength) characters." }
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) { return "That name contains a control character." }
        if name.uppercased() == "INBOX" { return "The inbox is always synced." }
        return nil
    }

    /// Case-insensitive membership, the way the server dedupes and matches names.
    static func contains(_ list: [String], _ name: String) -> Bool {
        list.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }
}

/// Reads `backfill_cursor` for one fact and drops the rest, so no provider position is held or shown.
struct MailboxSyncCursorFlags: Codable, Sendable {
    var googleRecovery = false

    private enum CodingKeys: String, CodingKey { case googleRecovery = "google_recovery" }

    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        googleRecovery = (try? container?.decodeNil(forKey: .googleRecovery)) == false
    }

    func encode(to encoder: Encoder) throws {}
}

/// The one-line sync headline, in the web card's priority order. Nil inputs never claim complete or stale.
struct MailboxSyncSummary: Equatable {
    enum Tone: Equatable { case neutral, progress, warning, good }

    let headline: String
    let detail: String?
    let tone: Tone
    let symbol: String

    /// The worker relays a successful check at least every ten minutes.
    static let staleAfter: TimeInterval = 20 * 60

    static func make(_ status: MailboxSyncStatus, now: Date) -> MailboxSyncSummary {
        guard let state = status.state else {
            return MailboxSyncSummary(
                headline: "Waiting for the first sync check",
                detail: "The worker hasn't reported this mailbox yet. A mailbox connected moments ago reports within a few minutes.",
                tone: .neutral, symbol: "clock"
            )
        }
        if let until = state.throttledUntil, until > now {
            return MailboxSyncSummary(
                headline: "Waiting on the sync budget until \(until.formatted(date: Calendar.current.isDate(until, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened))",
                detail: state.throttleReasonText.map { "Because \($0). Mail is retried automatically within its sync budget." }
                    ?? "Mail is retried automatically within its sync budget.",
                tone: .warning, symbol: "hourglass"
            )
        }
        if state.backfillCursor?.googleRecovery == true {
            return MailboxSyncSummary(headline: "Recovering mailbox sync", detail: "Google's change history is being reconciled with what Warmbly stored.", tone: .progress, symbol: "arrow.triangle.2.circlepath")
        }
        if let deferred = state.deferred, deferred > 0 {
            return MailboxSyncSummary(headline: "New mail was waiting on sync at the last check", detail: nil, tone: .warning, symbol: "tray.and.arrow.down")
        }
        if let last = state.lastSyncedAt, now.timeIntervalSince(last) > staleAfter {
            return MailboxSyncSummary(headline: "No recent successful sync check", detail: "Recovery isn't confirmed until a recent check succeeds.", tone: .warning, symbol: "exclamationmark.arrow.circlepath")
        }
        let synced = state.backfillSynced ?? 0
        switch state.backfillStatus {
        case "complete":
            return MailboxSyncSummary(headline: "Recent-mail import complete", detail: "Import completion doesn't confirm live sync is current.", tone: .good, symbol: "checkmark.circle")
        case "running":
            return MailboxSyncSummary(headline: "Importing recent mail: \(synced.formatted()) message\(synced == 1 ? "" : "s") so far", detail: nil, tone: .progress, symbol: "arrow.down.circle")
        case "pending":
            return MailboxSyncSummary(headline: "Import starts on the next pass", detail: nil, tone: .progress, symbol: "arrow.clockwise")
        default:
            return MailboxSyncSummary(headline: "Sync reported, import progress unknown", detail: nil, tone: .neutral, symbol: "questionmark.circle")
        }
    }
}

struct MailboxSyncPolicy: Codable, Sendable {
    var backfillDays: Int?
    var backfillMessages: Int?
    var dailyMessages: Int?
    var orgDailyMessages: Int?
    var fullCheckSeconds: Int?

    enum CodingKeys: String, CodingKey {
        case backfillDays = "backfill_days"
        case backfillMessages = "backfill_messages"
        case dailyMessages = "daily_messages"
        case orgDailyMessages = "org_daily_messages"
        case fullCheckSeconds = "full_check_seconds"
    }
}

struct MailboxSyncFolder: Codable, Hashable, Sendable {
    var name: String
    /// The canonical folder it files under: inbox, sent, drafts, spam, trash, archive or other.
    var folder: String?
}

// MARK: - Certificates (GET /emails/:id/certificates)

struct MailboxCertificates: Codable, Sendable {
    var smtp: MailboxServerCertificate?
    var imap: MailboxServerCertificate?
}

struct MailboxServerCertificate: Codable, Sendable {
    var host: String?
    var port: Int?
    var tlsUnverified: Bool?
    var tlsPin: String?
    var observed: MailboxObservedCertificate?

    enum CodingKeys: String, CodingKey {
        case host, port, observed
        case tlsUnverified = "tls_unverified"
        case tlsPin = "tls_pin"
    }

    /// The server is trusted on a pinned key rather than a certificate authority.
    var isPinned: Bool { tlsUnverified == true }

    /// The check saw a different key from the pinned one.
    var pinMismatch: Bool {
        guard isPinned, let pin = tlsPin, let seen = observed?.fingerprint else { return false }
        return pin.lowercased() != seen.lowercased()
    }
}

struct MailboxObservedCertificate: Codable, Sendable {
    var fingerprint: String?
    var subject: String?
    var issuer: String?
    var notAfter: String?
    var selfSigned: Bool?
    var trusted: Bool?

    enum CodingKeys: String, CodingKey {
        case fingerprint, subject, issuer, trusted
        case notAfter = "not_after"
        case selfSigned = "self_signed"
    }
}

enum MailboxFingerprint {
    /// Hex in colon-separated pairs, uppercase, for reading aloud and comparing.
    static func format(_ raw: String) -> String {
        var pairs: [String] = []
        var index = raw.startIndex
        while index < raw.endIndex {
            let next = raw.index(index, offsetBy: 2, limitedBy: raw.endIndex) ?? raw.endIndex
            pairs.append(String(raw[index..<next]))
            index = next
        }
        return pairs.joined(separator: ":").uppercased()
    }
}

// MARK: - Sending identity (GET /emails/:id/identity)

struct MailboxSendIdentity: Codable, Sendable {
    var supported: Bool?
    var provider: String?
    var mailboxEmail: String?
    var sendAsEmail: String?
    var identities: [MailboxSendAsIdentity]?
    var syncedAt: Date?
    /// "manual" or "provider".
    var signatureSource: String?
    var signatureImportedAt: Date?

    enum CodingKeys: String, CodingKey {
        case supported, provider, identities
        case mailboxEmail = "mailbox_email"
        case sendAsEmail = "send_as_email"
        case syncedAt = "synced_at"
        case signatureSource = "signature_source"
        case signatureImportedAt = "signature_imported_at"
    }
}

struct MailboxSendAsIdentity: Codable, Hashable, Sendable {
    var email: String
    var name: String?
    var isPrimary: Bool?
    var isDefault: Bool?
    var verified: Bool?

    enum CodingKeys: String, CodingKey {
        case email, name, verified
        case isPrimary = "is_primary"
        case isDefault = "is_default"
    }
}

// MARK: - Sending behaviour (GET/PUT /emails/:id/behavior, GET .../plan)

/// Minutes since local midnight in the mailbox's timezone; `weekdays` bit 0 = Monday ... bit 6 = Sunday.
struct MailboxSendingBehavior: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var dailyLimitMin: Int = 28
    var dailyLimitMax: Int = 32
    var hourlyLimitMin: Int = 5
    var hourlyLimitMax: Int = 9
    var gapMinSeconds: Int = 90
    var gapMaxSeconds: Int = 420
    var workStartMin: Int = 543
    var workStartMax: Int = 567
    var workEndMin: Int = 1038
    var workEndMax: Int = 1076
    var lunchEnabled: Bool = true
    var lunchEarliest: Int = 720
    var lunchLatest: Int = 810
    var lunchMinMinutes: Int = 30
    var lunchMaxMinutes: Int = 60
    var weekdays: Int = 31
    var timezone: String?

    enum CodingKeys: String, CodingKey {
        case enabled, weekdays, timezone
        case dailyLimitMin = "daily_limit_min"
        case dailyLimitMax = "daily_limit_max"
        case hourlyLimitMin = "hourly_limit_min"
        case hourlyLimitMax = "hourly_limit_max"
        case gapMinSeconds = "gap_min_seconds"
        case gapMaxSeconds = "gap_max_seconds"
        case workStartMin = "work_start_min"
        case workStartMax = "work_start_max"
        case workEndMin = "work_end_min"
        case workEndMax = "work_end_max"
        case lunchEnabled = "lunch_enabled"
        case lunchEarliest = "lunch_earliest"
        case lunchLatest = "lunch_latest"
        case lunchMinMinutes = "lunch_min_minutes"
        case lunchMaxMinutes = "lunch_max_minutes"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MailboxSendingBehavior()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        dailyLimitMin = try c.decodeIfPresent(Int.self, forKey: .dailyLimitMin) ?? d.dailyLimitMin
        dailyLimitMax = try c.decodeIfPresent(Int.self, forKey: .dailyLimitMax) ?? d.dailyLimitMax
        hourlyLimitMin = try c.decodeIfPresent(Int.self, forKey: .hourlyLimitMin) ?? d.hourlyLimitMin
        hourlyLimitMax = try c.decodeIfPresent(Int.self, forKey: .hourlyLimitMax) ?? d.hourlyLimitMax
        gapMinSeconds = try c.decodeIfPresent(Int.self, forKey: .gapMinSeconds) ?? d.gapMinSeconds
        gapMaxSeconds = try c.decodeIfPresent(Int.self, forKey: .gapMaxSeconds) ?? d.gapMaxSeconds
        workStartMin = try c.decodeIfPresent(Int.self, forKey: .workStartMin) ?? d.workStartMin
        workStartMax = try c.decodeIfPresent(Int.self, forKey: .workStartMax) ?? d.workStartMax
        workEndMin = try c.decodeIfPresent(Int.self, forKey: .workEndMin) ?? d.workEndMin
        workEndMax = try c.decodeIfPresent(Int.self, forKey: .workEndMax) ?? d.workEndMax
        lunchEnabled = try c.decodeIfPresent(Bool.self, forKey: .lunchEnabled) ?? d.lunchEnabled
        lunchEarliest = try c.decodeIfPresent(Int.self, forKey: .lunchEarliest) ?? d.lunchEarliest
        lunchLatest = try c.decodeIfPresent(Int.self, forKey: .lunchLatest) ?? d.lunchLatest
        lunchMinMinutes = try c.decodeIfPresent(Int.self, forKey: .lunchMinMinutes) ?? d.lunchMinMinutes
        lunchMaxMinutes = try c.decodeIfPresent(Int.self, forKey: .lunchMaxMinutes) ?? d.lunchMaxMinutes
        weekdays = try c.decodeIfPresent(Int.self, forKey: .weekdays) ?? d.weekdays
        timezone = try c.decodeIfPresent(String.self, forKey: .timezone)
    }

    /// The PUT body: every editable field, never the server-owned timezone.
    var patch: WorkspaceDocument {
        [
            "enabled": .bool(enabled),
            "daily_limit_min": .integer(dailyLimitMin), "daily_limit_max": .integer(dailyLimitMax),
            "hourly_limit_min": .integer(hourlyLimitMin), "hourly_limit_max": .integer(hourlyLimitMax),
            "gap_min_seconds": .integer(gapMinSeconds), "gap_max_seconds": .integer(gapMaxSeconds),
            "work_start_min": .integer(workStartMin), "work_start_max": .integer(workStartMax),
            "work_end_min": .integer(workEndMin), "work_end_max": .integer(workEndMax),
            "lunch_enabled": .bool(lunchEnabled),
            "lunch_earliest": .integer(lunchEarliest), "lunch_latest": .integer(lunchLatest),
            "lunch_min_minutes": .integer(lunchMinMinutes), "lunch_max_minutes": .integer(lunchMaxMinutes),
            "weekdays": .integer(weekdays),
        ]
    }

    /// Mirrors the backend validation so a save is refused with a reason before the round trip.
    var problem: String? {
        if dailyLimitMin < 1 || dailyLimitMax > 500 { return "Daily volume must be between 1 and 500 emails." }
        if dailyLimitMin > dailyLimitMax { return "The daily minimum cannot be above the maximum." }
        if hourlyLimitMin < 1 || hourlyLimitMax > 200 { return "Hourly volume must be between 1 and 200 emails." }
        if hourlyLimitMin > hourlyLimitMax { return "The hourly minimum cannot be above the maximum." }
        if gapMinSeconds < 30 || gapMaxSeconds > 86_400 { return "The delay between emails must be between 30 seconds and 24 hours." }
        if gapMinSeconds > gapMaxSeconds { return "The shortest delay cannot be above the longest." }
        if workStartMin > workStartMax { return "The earliest start cannot be after the latest start." }
        if workEndMin > workEndMax { return "The earliest finish cannot be after the latest finish." }
        if workStartMax >= workEndMin { return "The workday has to end after the latest possible start." }
        if lunchEarliest > lunchLatest { return "The lunch window is inverted." }
        if lunchMinMinutes > lunchMaxMinutes { return "The shortest break cannot be longer than the longest." }
        if lunchMaxMinutes > 240 { return "A break cannot run longer than 4 hours." }
        if lunchEnabled, lunchEarliest < workStartMax || lunchLatest + lunchMaxMinutes > workEndMin {
            return "The break has to fit inside the shortest possible workday."
        }
        if enabled, weekdays == 0 { return "Pick at least one sending day." }
        return nil
    }
}

struct MailboxDailyPlan: Codable, Sendable {
    var planDate: String?
    var timezone: String?
    var isWorkingDay: Bool?
    var dailyLimit: Int?
    var hourlyLimit: Int?
    var workStartMinute: Int?
    var workEndMinute: Int?
    var lunchStartMinute: Int?
    var lunchEndMinute: Int?
    var gapMinSeconds: Int?
    var gapMaxSeconds: Int?
    var sentToday: Int?
    var remainingToday: Int?

    enum CodingKeys: String, CodingKey {
        case timezone
        case planDate = "plan_date"
        case isWorkingDay = "is_working_day"
        case dailyLimit = "daily_limit"
        case hourlyLimit = "hourly_limit"
        case workStartMinute = "work_start_minute"
        case workEndMinute = "work_end_minute"
        case lunchStartMinute = "lunch_start_minute"
        case lunchEndMinute = "lunch_end_minute"
        case gapMinSeconds = "gap_min_seconds"
        case gapMaxSeconds = "gap_max_seconds"
        case sentToday = "sent_today"
        case remainingToday = "remaining_today"
    }
}

enum MailboxClock {
    /// Minutes since midnight as "HH:MM".
    static func text(_ minutes: Int) -> String {
        let m = max(0, min(1439, minutes))
        return String(format: "%02d:%02d", m / 60, m % 60)
    }

    static func date(_ minutes: Int) -> Date {
        Calendar.current.startOfDay(for: .now).addingTimeInterval(TimeInterval(max(0, min(1439, minutes)) * 60))
    }

    static func minutes(_ date: Date) -> Int {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }

    /// "1m 30s" style rendering for a gap in seconds.
    static func gap(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let rest = seconds % 60
        return rest == 0 ? "\(seconds / 60)m" : "\(seconds / 60)m \(rest)s"
    }
}

// MARK: - Tracking domain (GET/PATCH /emails/:id/track, POST .../verify)

struct MailboxTrackingDomain: Codable, Sendable {
    var trackingDomain: String?
    var trackingDomainVerified: Bool?
    var trackingDomainVerifiedAt: Date?
    var cnameTarget: String?
    var txtName: String?
    var txtValue: String?
    /// verified, unset, no_target, not_found, wrong_target, proof_missing, lookup_error or pending.
    var status: String?
    var message: String?
    var observed: String?
    var trackingHostUnresolvable: Bool?

    enum CodingKeys: String, CodingKey {
        case status, message, observed
        case trackingDomain = "tracking_domain"
        case trackingDomainVerified = "tracking_domain_verified"
        case trackingDomainVerifiedAt = "tracking_domain_verified_at"
        case cnameTarget = "cname_target"
        case txtName = "txt_name"
        case txtValue = "txt_value"
        case trackingHostUnresolvable = "tracking_host_unresolvable"
    }

    var tone: Tone {
        switch status {
        case "verified": .emerald
        case "unset": .slate
        case "pending": .amber
        default: .rose
        }
    }
}

// MARK: - Warmup filter tag (GET/PUT/DELETE /emails/:id/warmup-filter-tag)

struct MailboxFilterTag: Codable, Sendable {
    var tag: String?
}

// MARK: - Hold / resume (POST /emails/:id/hold|release|resume-sending)

struct MailboxSendPauseRelease: Codable, Sendable {
    var holdReleased: Bool?
    var cooldownCleared: Bool?

    enum CodingKeys: String, CodingKey {
        case holdReleased = "hold_released"
        case cooldownCleared = "cooldown_cleared"
    }
}

// MARK: - Bulk (POST /emails/bulk/*)

struct MailboxBulkResponse: Codable, Sendable {
    var succeeded: Int?
    var failed: Int?
    var results: [MailboxBulkResult]?
}

struct MailboxBulkResult: Codable, Sendable {
    var id: String
    var ok: Bool
    var code: String?
    var message: String?
}

// MARK: - Partner enablement (GET /emails/partner)

struct MailboxPartnerRow: Codable, Sendable {
    var emailAccountID: String
    /// "off", "warmup_only" or "sending_warmup".
    var enablement: String?
    /// The partner attached it, so it is removed or reconnected there.
    var managed: Bool?

    enum CodingKeys: String, CodingKey {
        case enablement, managed
        case emailAccountID = "email_account_id"
    }

    var enablementLabel: String {
        switch enablement {
        case "off": "Off by your partner"
        case "warmup_only": "Warmup only"
        default: "Sending and warmup"
        }
    }
}

extension APIError {
    /// The HTTP status of a server refusal, 0 for anything else.
    var httpStatusForMailbox: Int {
        if case let .server(status, _) = self { return status }
        return 0
    }
}

// MARK: - Allowance (GET /emails/allowance)

/// How many mailboxes the workspace holds, how many it may hold and why (`models.MailboxAllowance`).
struct MailboxAllowance: Codable, Sendable {
    var used: Int?
    /// Nil is unlimited.
    var allowance: Int?
    var remaining: Int?
    /// "unlimited", "free", "override", "plan" or "fair_use".
    var basis: String?
    var sendsPerMailbox: Int?
    var planDailySends: Int?
    var planName: String?
    var paid: Bool?
    var pendingRequest: MailboxAllowanceRequest?

    enum CodingKeys: String, CodingKey {
        case used, allowance, remaining, basis, paid
        case sendsPerMailbox = "sends_per_mailbox"
        case planDailySends = "plan_daily_sends"
        case planName = "plan_name"
        case pendingRequest = "pending_request"
    }

    var isFull: Bool { allowance != nil && (remaining ?? 0) <= 0 }
    /// A workspace with no plan and no free allowance holds none.
    var needsPlan: Bool { paid != true && allowance == 0 }
}

struct MailboxAllowanceRequest: Codable, Sendable {
    var id: String?
    var requested: Int?
    var status: String?
    var submittedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, requested, status
        case submittedAt = "submitted_at"
    }
}

// MARK: - Warmup history (GET /analytics/warmup?email_id=)

/// One mailbox's warmup exchange over a date range (`models.WarmupAnalytics`).
struct MailboxWarmupHistory: Codable, Sendable {
    var summary: Summary?
    var dailyStats: [Day]?

    enum CodingKeys: String, CodingKey {
        case summary
        case dailyStats = "daily_stats"
    }

    struct Summary: Codable, Sendable {
        var totalSent: Int?
        var totalReplied: Int?
        /// Verified warmup mail that arrived from partners; older servers omit it.
        var totalReceived: Int?
        var averageDaily: Double?
        /// Percentage of sends answered.
        var replyRate: Double?
        /// Percentage of planned volume sent on days with a plan.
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

    struct Day: Codable, Sendable, Identifiable {
        /// "YYYY-MM-DD"
        var date: String
        var emailsSent: Int?
        var emailsReplied: Int?
        var emailsReceived: Int?
        var targetVolume: Int?
        var active: Bool?

        var id: String { date }
        var day: Date? { MailboxFormat.parseDay(date) }

        enum CodingKeys: String, CodingKey {
            case date, active
            case emailsSent = "emails_sent"
            case emailsReplied = "emails_replied"
            case emailsReceived = "emails_received"
            case targetVolume = "target_volume"
        }
    }
}

// MARK: - Diagnostic participation (PATCH /emails/:id)

/// The participation fields of `models.UpdateEmail`; nil fields are left out.
struct MailboxParticipationBody: Encodable {
    /// "diagnostic" or "off"; "legacy" is never written.
    var testMode: String?
    var testSendEnabled: Bool?
    var testReceiveEnabled: Bool?
    /// 0 uses the configured caps.
    var sharedDailyLimit: Int?
    var rollingRecipientLimit: Int?

    enum CodingKeys: String, CodingKey {
        case testMode = "test_mode"
        case testSendEnabled = "test_send_enabled"
        case testReceiveEnabled = "test_receive_enabled"
        case sharedDailyLimit = "shared_daily_limit"
        case rollingRecipientLimit = "rolling_recipient_limit"
    }
}

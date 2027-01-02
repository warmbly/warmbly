import SwiftUI

// MARK: - Days

/// A day in the campaign's own zone: only the date part is read and shown pinned to UTC, never shifted to the device's zone.
struct ProjectionDay: Hashable, Comparable, Sendable {
    let iso: String
    let date: Date

    init?(_ raw: String) {
        let head = String(raw.prefix(10))
        let parts = head.split(separator: "-")
        guard head.count == 10, parts.count == 3,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard let date = calendar.date(from: DateComponents(year: y, month: m, day: d)),
              calendar.component(.day, from: date) == d else { return nil }
        self.iso = head
        self.date = date
    }

    var label: String {
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()
        style.timeZone = .gmt
        return date.formatted(style)
    }

    var short: String {
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day()
        style.timeZone = .gmt
        return date.formatted(style)
    }

    static func < (a: Self, b: Self) -> Bool { a.iso < b.iso }
}

// MARK: - Result

/// POST /campaigns-estimate as answered; unsent fields stay nil, never shown as zero.
struct CampaignProjection: Sendable {
    struct Warmup: Sendable {
        let mailboxes: Int?
        let perDay: Int?
        let perDayWithout: Int?
        let replyRate: Int?
    }

    struct Day: Identifiable, Sendable {
        let id: Int
        let raw: String
        let day: ProjectionDay?
        let sendingDay: Bool
        let capacity: Int?
        let sends: Int?
        let firstEmails: Int?
        let followUps: Int?
        let warmup: Int?
    }

    struct Sender: Identifiable, Sendable {
        let id: String
        let email: String
        let provider: String
        let state: String
        let firstDayCap: Int?
        let steadyCap: Int?
        let warmupPerDay: Int?
        let warmupWithout: Int?
        let fullCapAt: ProjectionDay?
    }

    struct Scenario: Identifiable, Sendable {
        let id: Int
        let kind: String
        let value: Int?
        let finish: ProjectionDay?
    }

    let recipients: Int?
    let mailboxes: Int?
    let dailyCapacity: Int?
    let remainingToday: Int?
    let sendingDays: Int?
    let finish: ProjectionDay?
    let steps: Int?
    let totalSends: Int?
    let firstTouch: ProjectionDay?
    let steadyCapacity: Int?
    let fullCapacityAt: ProjectionDay?
    let ramping: Int?
    let held: Int?
    let warmup: Warmup?
    let otherCampaignsPerDay: Int?
    let bottleneck: String
    let timeline: [Day]
    let senders: [Sender]
    /// Nil when the server reported no scenarios at all (an older backend), empty when none would finish sooner.
    let scenarios: [Scenario]?

    /// Server bounds on the lists (models.CampaignEstimateTimelineMax, CampaignEstimateSendersMax).
    static let timelineMax = 120
    static let sendersMax = 200

    init(_ r: WorkspaceDocument) {
        let n = Self.number
        recipients = n(r, "recipients")
        mailboxes = n(r, "mailboxes")
        dailyCapacity = n(r, "daily_capacity")
        remainingToday = n(r, "remaining_today")
        sendingDays = n(r, "sending_days")
        finish = ProjectionDay(r.text("estimated_finish_at"))
        steps = n(r, "steps")
        totalSends = n(r, "total_sends")
        firstTouch = ProjectionDay(r.text("first_touch_finish_at"))
        steadyCapacity = n(r, "steady_capacity")
        fullCapacityAt = ProjectionDay(r.text("full_capacity_at"))
        ramping = n(r, "ramping")
        held = n(r, "held")
        if case .object(let w)? = r["warmup"] {
            warmup = Warmup(mailboxes: n(w, "mailboxes"), perDay: n(w, "per_day"),
                            perDayWithout: n(w, "per_day_without"), replyRate: n(w, "reply_rate"))
        } else {
            warmup = nil
        }
        otherCampaignsPerDay = n(r, "other_campaigns_per_day")
        bottleneck = r.text("bottleneck")
        timeline = r.rows("timeline").enumerated().map { i, d in
            Day(id: i, raw: d.text("date"), day: ProjectionDay(d.text("date")), sendingDay: d.flag("sending_day"),
                capacity: n(d, "capacity"), sends: n(d, "sends"), firstEmails: n(d, "first_emails"),
                followUps: n(d, "follow_ups"), warmup: n(d, "warmup"))
        }
        senders = r.rows("senders").enumerated().map { i, s in
            Sender(id: s.recordID.isEmpty ? "row-\(i)" : s.recordID, email: s.text("email"), provider: s.text("provider"),
                   state: s.text("state"), firstDayCap: n(s, "first_day_cap"), steadyCap: n(s, "steady_cap"),
                   warmupPerDay: n(s, "warmup_per_day"), warmupWithout: n(s, "warmup_without"),
                   fullCapAt: ProjectionDay(s.text("full_cap_at")))
        }
        if case .array? = r["scenarios"] {
            scenarios = r.rows("scenarios").enumerated().map { i, s in
                Scenario(id: i, kind: s.text("kind"), value: n(s, "value"), finish: ProjectionDay(s.text("finish_at")))
            }
        } else {
            scenarios = nil
        }
    }

    private static func number(_ d: WorkspaceDocument, _ key: String) -> Int? {
        if case .number(let v)? = d[key] { return PreciseInteger.exact(v) }
        return nil
    }

    /// Why no finish day was given, worded for what the server's figures show.
    var finishText: String {
        if let finish { return finish.label }
        if recipients == 0 { return "No recipients yet" }
        if mailboxes == 0 { return "No mailbox can send" }
        if dailyCapacity == 0 && (steadyCapacity ?? 0) == 0 { return "No sending capacity" }
        if recipients == nil || mailboxes == nil { return "Not reported" }
        return "Beyond the estimate's horizon"
    }

    var firstTouchText: String {
        if let firstTouch { return firstTouch.label }
        return recipients == 0 ? "No recipients yet" : finish == nil ? finishText : "Not reported"
    }

    static func count(_ value: Int?) -> String { value.map { $0.formatted() } ?? "Not reported" }

    static let bottlenecks: [String: String] = [
        "campaign_limit": "The campaign's daily limit per mailbox.",
        "campaign_ramp": "The campaign's ramp-up is still climbing.",
        "warmup_graduation": "Mailboxes are still graduating from warmup.",
        "spacing": "The minimum gap between sends from each mailbox.",
        "other_campaigns": "Other campaigns share these mailboxes.",
        "health": "Some mailboxes are slowed down for health.",
        "held": "Some mailboxes are held and send nothing today.",
        "workspace_risk": "The workspace's sending is limited while risk is high.",
        "org_daily_limit": "The workspace's daily sending limit.",
        "sending_behavior": "The mailboxes' sending behavior settings.",
    ]

    static let states: [String: String] = [
        "ready": "Ready", "ramping": "Warming up", "throttled": "Throttled", "health_hold": "Held for health",
        "domain_auth": "Domain authentication failing", "resting": "Resting", "no_worker": "Not connected to a worker",
        "send_recovery": "Recovering", "send_cooldown": "Cooling down", "send_authority": "Not cleared to send",
    ]

    static func stateLabel(_ raw: String) -> String {
        states[raw] ?? (raw.isEmpty ? "Not reported" : raw.workspaceLabel)
    }

    static func scenarioLabel(_ s: Scenario) -> String {
        let v = s.value.map { $0.formatted() } ?? "?"
        switch s.kind {
        case "replies": return "If \(v)% reply"
        case "more_mailboxes": return "With \(v) more mailbox\(s.value == 1 ? "" : "es")"
        case "every_day": return "Sending \(v) days a week"
        default: return s.kind.workspaceLabel
        }
    }
}

// MARK: - Request

/// One estimate body plus coverage notes; values are checked against server bounds and explained, never silently clamped or dropped.
struct CampaignEstimateRequest: Equatable, Sendable {
    var body: WorkspaceDocument
    /// What the estimate does and does not cover, shown beside the result.
    var notes: [String] = []
    /// Set when the body would be refused; nothing is sent and this is shown instead.
    var issue: String?
    /// The campaign's own zone, or nil when it follows the workspace's.
    var zone: String?

    static let fields = ["segment_ids", "email_tag_ids", "daily_limit", "days", "timezone", "start_date",
                         "start_time", "end_time", "step_waits", "warmup_graduation", "ramp_enabled",
                         "ramp_start", "ramp_increment", "ramp_ceiling", "priority", "allocation_mode",
                         "allocation_weight", "reserved_slots", "campaign_id"]
    static let dailyLimits = 3...5000
    static let waitDays = 0...365
    static let followUpsMax = 30
    static let segmentsMax = 20

    var zoneNote: String {
        if let zone, !zone.isEmpty { return "Days are calendar days in \(zone)." }
        return "Days are calendar days in the workspace's time zone."
    }

    /// A draft as the creation flow holds it, using the estimate's own field names.
    static func draft(_ draft: WorkspaceDocument) -> Self {
        var body = draft.only(fields)
        var out = Self(body: [:], zone: draft.text("timezone").isEmpty ? nil : draft.text("timezone"))
        if body["segment_ids"] == nil { body["segment_ids"] = .array([]) }
        let segments = body["segment_ids"]?.items ?? []
        if segments.count > segmentsMax {
            out.issue = "A campaign can link at most \(segmentsMax) lists; this one has \(segments.count)."
        }
        if let raw = body["daily_limit"] {
            switch PreciseIntegerState(raw) {
            case .whole(let v) where dailyLimits.contains(v): break
            case .unset: body["daily_limit"] = nil
            default: out.issue = out.issue ?? "The daily limit must be a whole number from 3 to 5,000."
            }
        }
        if let raw = body["days"] {
            switch PreciseIntegerState(raw) {
            case .whole(let v) where (0...127).contains(v): break
            case .unset: body["days"] = nil
            default: out.issue = out.issue ?? "The sending days couldn't be read."
            }
        }
        if let raw = body["step_waits"] {
            let waits = raw.items.map { PreciseIntegerState($0).value }
            out.apply(waits: waits, to: &body)
        }
        out.body = body
        return out
    }

    /// A saved campaign read fresh: its linked lists, sender pool, start and steps, with the what-if values on top.
    static func saved(_ campaign: Campaign, steps: [CampaignStep], segmentIDs: [String], dailyLimit: Int?,
                      everyDay: Bool, now: Date = .now) -> Self {
        var body: WorkspaceDocument = ["campaign_id": .string(campaign.id), "segment_ids": .strings(segmentIDs)]
        var out = Self(body: [:], zone: (campaign.timezone ?? "").isEmpty ? nil : campaign.timezone)
        if let dailyLimit {
            if dailyLimits.contains(dailyLimit) { body["daily_limit"] = .integer(dailyLimit) }
            else { out.issue = "The daily limit must be a whole number from 3 to 5,000." }
        }
        // Linked lists the request leaves out are counted as withdrawn, so every linked one is sent.
        if segmentIDs.count > segmentsMax {
            out.issue = out.issue ?? "This campaign links \(segmentIDs.count) lists; an estimate takes at most \(segmentsMax)."
        }
        if campaign.senderStrategy == "tags", let tags = campaign.emailTags, !tags.isEmpty {
            body["email_tag_ids"] = .strings(tags)
        }
        // The server takes the start only from the request, never from the saved campaign.
        if let start = campaign.startDate, start > now {
            body["start_date"] = .string(start.formatted(.iso8601))
            out.notes.append("Starts \(start.formatted(date: .abbreviated, time: .shortened)) (your device's time).")
        }
        let customHours = campaign.windows.contains { !$0.isEmpty }
        if everyDay {
            if customHours {
                out.notes.append("This campaign sends on its own hours for each day, so “every day” isn't applied.")
            } else {
                body["days"] = .integer(127)
            }
        }
        let ordered = steps.sorted { ($0.position ?? 0) < ($1.position ?? 0) }
        let emails = ordered.filter(\.isEmail)
        let others = ordered.count - emails.count
        if others > 0 {
            out.notes.append("Follows the \(emails.count) email\(emails.count == 1 ? "" : "s") in order. \(others) other step\(others == 1 ? " (a branch, wait or action) is" : "s (branches, waits or actions) are") not simulated.")
        }
        if emails.isEmpty { out.notes.append("No email step is saved yet, so one email per lead is assumed.") }
        out.apply(waits: emails.dropFirst().map { $0.waitAfter ?? 0 }, to: &body)
        if let status = campaign.status, !status.isEmpty, status != "draft" {
            out.notes.append("Counts every lead from the first email, including leads the campaign already reached.")
        }
        out.notes.append("Assumes nobody replies or unsubscribes.")
        out.body = body
        return out
    }

    /// Sends follow-up waits as they are; past the server's 30 it estimates the first 31 emails and says so.
    private mutating func apply(waits: [Int?], to body: inout WorkspaceDocument) {
        if let bad = waits.firstIndex(where: { $0.map { !Self.waitDays.contains($0) } ?? true }) {
            let shown = waits[bad].map { "\($0.formatted()) days" } ?? "an unreadable wait"
            issue = issue ?? "Email \(bad + 2) waits \(shown); an estimate takes 0 to 365 days."
            body["step_waits"] = nil
            return
        }
        let values = waits.compactMap { $0 }
        if values.count > Self.followUpsMax {
            notes.append("Covers the first \(Self.followUpsMax + 1) of \(values.count + 1) emails; an estimate simulates at most \(Self.followUpsMax) follow-ups.")
        }
        let sent = Array(values.prefix(Self.followUpsMax))
        body["step_waits"] = sent.isEmpty ? nil : .array(sent.map(WorkspaceValue.integer))
    }
}

// MARK: - Loading

/// Loads one estimate at a time for the open workspace and sign-in; a newer query, scope or reset discards older answers.
@MainActor @Observable
final class CampaignEstimateLoader {
    struct Failure: Equatable {
        let message: String
        let retryable: Bool
    }

    private(set) var result: CampaignProjection?
    /// The request `result` answers, with its notes.
    private(set) var request: CampaignEstimateRequest?
    private(set) var loading = false
    private(set) var failure: Failure?
    private(set) var updatedAt: Date?
    private var generation = 0

    /// Clears what was shown, so nothing from an earlier query, workspace or sign-in stays on screen.
    func reset() {
        generation += 1
        result = nil
        request = nil
        failure = nil
        loading = false
        updatedAt = nil
    }

    func load(session: SessionStore, api: APIClient,
              prepare: @escaping @Sendable () async throws -> CampaignEstimateRequest) async {
        reset()
        guard let owner = session.workspaceOwner else {
            failure = Failure(message: "The workspace is still opening. Try again in a moment.", retryable: true)
            return
        }
        let gen = generation
        let identity = session.shellIdentity
        loading = true
        defer { if gen == generation { loading = false } }
        do {
            let (asked, value) = try await Self.bound(owner) { () async throws -> (CampaignEstimateRequest, WorkspaceValue?) in
                let asked = try await prepare()
                guard asked.issue == nil else { return (asked, nil) }
                let value = try await api.change(.post, "campaigns-estimate", asked.body)
                return (asked, value)
            }
            guard gen == generation, session.workspaceOwner == owner, session.shellIdentity == identity else { return }
            if let issue = asked.issue {
                failure = Failure(message: issue, retryable: false)
                return
            }
            guard let value, case .object(let record) = value else {
                throw WorkspaceIssue("The estimate came back in a form that couldn't be read.")
            }
            request = asked
            result = CampaignProjection(record)
            updatedAt = .now
        } catch is CancellationError {
        } catch {
            guard gen == generation, session.workspaceOwner == owner, session.shellIdentity == identity else { return }
            failure = Self.failure(error, session: session, orgID: owner.orgID)
        }
    }

    nonisolated private static func bound<T: Sendable>(_ owner: WorkspaceOwner, _ body: @Sendable () async throws -> T) async throws -> T {
        try await WorkspaceContext.$owner.withValue(owner) { try await body() }
    }

    private static func failure(_ error: Error, session: SessionStore, orgID: String) -> Failure {
        if let api = error as? APIError {
            switch api {
            case let .server(status, payload) where status == 403:
                if let code = payload?.code, code == "organization_suspended" || code == "organization_cancelled" {
                    session.notePartnerRefusal(code, in: orgID)
                    return Failure(message: payload?.message ?? "This workspace is paused, so estimates aren't available.", retryable: false)
                }
                return Failure(message: "Your access in this workspace doesn't include campaign estimates.", retryable: true)
            case let .server(status, _) where status == 404:
                return Failure(message: "This campaign, or a list it links, is no longer available in this workspace.", retryable: true)
            case let .server(status, payload) where status == 400:
                return Failure(message: payload?.message ?? "The estimate couldn't use these settings.", retryable: true)
            default:
                return Failure(message: api.localizedDescription, retryable: true)
            }
        }
        return Failure(message: error.localizedDescription, retryable: true)
    }

    /// Why an estimate can't be asked for now, or nil when it can.
    static func unavailable(_ session: SessionStore) -> String? {
        let access = CampaignAccess(session: session)
        if access.restricted { return "Estimates aren't available with restricted access." }
        if !access.view { return "Estimates need permission to view campaigns in this workspace." }
        if !session.workspaceWritable {
            return "This workspace is paused by the partner that manages it, so estimates aren't available until it's resumed."
        }
        return nil
    }
}

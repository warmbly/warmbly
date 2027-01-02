import Combine
import SwiftUI

// Typed activity reports; every wire field is optional so an older server shows a gap instead of failing.

/// GET /campaigns/:id/send-plan (models.CampaignSendPlan).
struct CampaignSendPlan: Decodable, Sendable {
    var campaignID: String?
    var status: String?
    var day: String?
    var timezone: String?
    var computedAt: Date?
    var stale: Bool?
    var configuredCeiling: Int?
    var projectedToday: Int?
    var sentToday: Int?
    var expectedRemaining: Int?
    var bottleneck: String?
    var limits: [Limit]?
    var window: Window?
    var leads: Leads?
    var mailboxes: [Mailbox]?
    var organization: Allowance?
    var nextWakeAt: Date?

    enum CodingKeys: String, CodingKey {
        case status, day, timezone, stale, bottleneck, limits, window, leads, mailboxes, organization
        case campaignID = "campaign_id", computedAt = "computed_at", configuredCeiling = "configured_ceiling"
        case projectedToday = "projected_today", sentToday = "sent_today", expectedRemaining = "expected_remaining"
        case nextWakeAt = "next_wake_at"
    }

    struct Limit: Decodable, Sendable, Hashable {
        var kind: String
        var emails: Int?
        var mailboxes: Int?
    }

    struct Window: Decodable, Sendable {
        var sendingDay: Bool?
        var openNow: Bool?
        var opensAt: Date?
        var closesAt: Date?
        var minutesLeft: Int?
        var startsAt: Date?
        var endsAt: Date?

        enum CodingKeys: String, CodingKey {
            case sendingDay = "sending_day", openNow = "open_now", opensAt = "opens_at", closesAt = "closes_at"
            case minutesLeft = "minutes_left", startsAt = "starts_at", endsAt = "ends_at"
        }
    }

    struct Leads: Decodable, Sendable {
        var dueNow: Int?
        var dueLaterToday: Int?
        var newLeadsDueToday: Int?
        var waitingOnStep: Int?
        var waitingOnCondition: Int?
        var held: Int?
        var waitingOnSender: Int?
        var waitingOnProviderLimit: Int?
        var newLeadsStartedToday: Int?
        var maxNewLeadsPerDay: Int?
        var nextDueAt: Date?

        enum CodingKeys: String, CodingKey {
            case held
            case dueNow = "due_now", dueLaterToday = "due_later_today", newLeadsDueToday = "new_leads_due_today"
            case waitingOnStep = "waiting_on_step", waitingOnCondition = "waiting_on_condition"
            case waitingOnProviderLimit = "waiting_on_provider_limit"
            case waitingOnSender = "waiting_on_sender", newLeadsStartedToday = "new_leads_started_today"
            case maxNewLeadsPerDay = "max_new_leads_per_day", nextDueAt = "next_due_at"
        }
    }

    struct Mailbox: Decodable, Sendable, Identifiable {
        var id: String
        var email: String?
        var provider: String?
        var configuredCap: Int?
        var capToday: Int?
        var limitedBy: String?
        var sentToday: Int?
        var sentByOtherCampaigns: Int?
        var expectedRemaining: Int?
        var state: String?
        var reopensAt: Date?
        var health: String?
        var minGapSeconds: Int?
        var graduation: Graduation?

        enum CodingKeys: String, CodingKey {
            case id, email, provider, state, health, graduation
            case configuredCap = "configured_cap", capToday = "cap_today", limitedBy = "limited_by"
            case sentToday = "sent_today", sentByOtherCampaigns = "sent_by_other_campaigns"
            case expectedRemaining = "expected_remaining", reopensAt = "reopens_at", minGapSeconds = "min_gap_seconds"
        }
    }

    struct Graduation: Decodable, Sendable {
        var ceiling: Int?
        var mailboxCap: Int?
        var daysToFullCap: Int?
        var held: Bool?

        enum CodingKeys: String, CodingKey {
            case ceiling, held
            case mailboxCap = "mailbox_cap", daysToFullCap = "days_to_full_cap"
        }
    }

    struct Allowance: Decodable, Sendable {
        var dailyLimit: Int?
        var sentToday: Int?
        var remaining: Int?

        enum CodingKeys: String, CodingKey {
            case remaining
            case dailyLimit = "daily_limit", sentToday = "sent_today"
        }
    }

    /// The campaign's own clock; the window's times are read on it.
    var clock: TimeZone { timezone.flatMap(TimeZone.init(identifier:)) ?? .gmt }
}

/// GET /campaigns/:id/lead-timezones (models.CampaignLeadTimezones).
struct CampaignLeadTimezones: Decodable, Sendable {
    var timezoneMode: String?
    var timezone: String?
    var total: Int?
    var unknown: Int?
    var resolving: Int?
    var zones: [Zone]?

    enum CodingKeys: String, CodingKey {
        case timezone, total, unknown, resolving, zones
        case timezoneMode = "timezone_mode"
    }

    struct Zone: Decodable, Sendable, Hashable {
        var timezone: String
        var country: String?
        var leads: Int?
    }
}

/// GET /campaigns/:id/warmup-placement.
struct CampaignWarmupPlacement: Decodable, Sendable {
    var days: Int?
    var data: [Row]?

    struct Counts: Decodable, Sendable {
        var sent: Int?
        var reported: Int?
        var inbox: Int?
        var tabs: Int?
        var spam: Int?
        var rescued: Int?
        var group: String?
    }

    struct Row: Decodable, Sendable {
        var sequenceID: String
        /// Nil is the step's own copy, the Original.
        var variantID: String?
        var placement: Counts?
        var byGroup: [Counts]?

        enum CodingKeys: String, CodingKey {
            case placement
            case sequenceID = "sequence_id", variantID = "variant_id", byGroup = "by_group"
        }
    }
}

/// GET /campaigns/:id/ab-analysis (models.ABWinnerAnalysis).
struct CampaignABAnalysis: Decodable, Sendable {
    var winningRule: String?
    var confidence: String?
    var winnerID: String?
    var winnerName: String?
    var variants: [VariantStats]?
    var steps: [Step]?

    enum CodingKeys: String, CodingKey {
        case confidence, variants, steps
        case winningRule = "winning_rule", winnerID = "winner_id", winnerName = "winner_name"
    }

    /// Campaign-level variants, counted in sends.
    struct VariantStats: Decodable, Sendable {
        var variantID: String?
        var variantName: String?
        var totalSent: Int?
        var opened: Int?
        var clicked: Int?
        var replied: Int?
        var bounced: Int?
        var openRate: Double?
        var clickRate: Double?
        var replyRate: Double?
        var bounceRate: Double?

        enum CodingKeys: String, CodingKey {
            case opened, clicked, replied, bounced
            case variantID = "variant_id", variantName = "variant_name", totalSent = "total_sent"
            case openRate = "open_rate", clickRate = "click_rate", replyRate = "reply_rate", bounceRate = "bounce_rate"
        }
    }

    /// One arm of a step split, counted in contacts. Rates are percentages over delivered contacts.
    struct Arm: Decodable, Sendable {
        var variantID: String?
        var name: String?
        var isControl: Bool?
        var isActive: Bool?
        var sent: Int?
        var bounced: Int?
        var delivered: Int?
        var opened: Int?
        var clicked: Int?
        var replied: Int?
        var openRate: Double?
        var clickRate: Double?
        var replyRate: Double?
        var bounceRate: Double?

        enum CodingKeys: String, CodingKey {
            case name, sent, bounced, delivered, opened, clicked, replied
            case variantID = "variant_id", isControl = "is_control", isActive = "is_active"
            case openRate = "open_rate", clickRate = "click_rate", replyRate = "reply_rate", bounceRate = "bounce_rate"
        }

        var key: String { variantID ?? "original" }
    }

    struct Winner: Decodable, Sendable {
        var variantID: String?
        var isControl: Bool?
        var name: String?

        enum CodingKeys: String, CodingKey {
            case name
            case variantID = "variant_id", isControl = "is_control"
        }

        var key: String { variantID ?? "original" }
    }

    struct Step: Decodable, Sendable {
        var stepID: String
        var arms: [Arm]?
        var winner: Winner?
        var confidence: String?
        var pValue: Double?
        var promotedAt: Date?

        enum CodingKeys: String, CodingKey {
            case arms, winner, confidence
            case stepID = "step_id", pValue = "p_value", promotedAt = "promoted_at"
        }
    }
}

/// One row of GET /campaigns/:id/ab-variants.
struct CampaignABVariantRow: Decodable, Sendable, Identifiable {
    var id: String
    var stepID: String?
    var name: String?
    var weight: Int?
    var isControl: Bool?
    var isActive: Bool?
    var promotedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, name, weight
        case stepID = "step_id", isControl = "is_control", isActive = "is_active", promotedAt = "promoted_at"
    }
}

struct CampaignDataEnvelope<Row: Decodable & Sendable>: Decodable, Sendable {
    var data: [Row]?
}

/// Names steps and their arms the way the sequence shows them, so a report never prints an id.
struct CampaignStepNames: Sendable {
    var steps: [CampaignStep] = []
    var variants: [CampaignABVariantRow] = []

    func step(_ id: String) -> String {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return "A removed step" }
        let step = steps[index]
        let label = step.name?.trimmedField.insightNonEmpty ?? step.subject?.trimmedField.insightNonEmpty
        return "Step \(index + 1)" + (label.map { " · \($0)" } ?? "")
    }

    /// The Original for a nil id; otherwise the variant's own name.
    func arm(_ variantID: String?) -> String {
        guard let variantID else { return "Original" }
        guard let row = variants.first(where: { $0.id == variantID }) else { return "A removed variant" }
        if row.isControl == true { return "Original" }
        return row.name?.trimmedField.insightNonEmpty ?? "Unnamed variant"
    }

    func stepPosition(_ id: String) -> Int { steps.firstIndex { $0.id == id } ?? .max }

    /// Steps, sorted as the sequence runs. Variants are listed only where this member may read them.
    static func load(_ api: APIClient, campaignID: String, variants: Bool) async -> CampaignStepNames {
        var names = CampaignStepNames()
        if let steps: [CampaignStep] = try? await api.get("campaigns/\(campaignID)/steps") {
            names.steps = steps.sorted { ($0.position ?? 0) < ($1.position ?? 0) }
        }
        if variants, let rows: CampaignDataEnvelope<CampaignABVariantRow> = try? await api.get("campaigns/\(campaignID)/ab-variants") {
            names.variants = rows.data ?? []
        }
        return names
    }
}

extension String {
    var insightNonEmpty: String? { isEmpty ? nil : self }
}

/// Why a report could not be read, said for this member rather than as a status code.
enum CampaignInsightFailure {
    static func message(_ error: Error) -> String {
        if let api = error as? APIError, case .server(let status, _) = api {
            switch status {
            case 403: return "Your role in this workspace doesn't include this report."
            case 404: return "This campaign is no longer available, or it is outside what was shared with you."
            default: break
            }
        }
        return error.localizedDescription
    }
}

/// Loads one report; a passing failure keeps the last answer (stale), while a refusal, missing report or changed context drops it.
@MainActor @Observable
final class CampaignInsightLoad<Value: Decodable & Sendable> {
    private(set) var value: Value?
    private(set) var issue: String?
    private(set) var loading = false
    private(set) var loadedAt: Date?
    private var generation = 0
    /// What `value` was read for.
    private var key: CampaignInsightKey?

    func load(_ env: AppEnvironment, _ path: String, query: [String: String?] = [:]) async {
        let here = CampaignInsightKey(env.session, path: path, query: query)
        if here != key { clear(); key = here }
        generation += 1
        let request = generation
        loading = true
        defer { if request == generation { loading = false } }
        do {
            let api = env.api
            let fresh: Value = try await WorkspaceContext.$owner.withValue(here.owner) {
                try await api.get(path, query: query)
            }
            try Task.checkCancellation()
            // Answered for a member, workspace or access that is no longer on screen: it never lands.
            guard request == generation, here == key, here == CampaignInsightKey(env.session, path: path, query: query) else { return }
            value = fresh
            issue = nil
            loadedAt = .now
        } catch is CancellationError {
            return
        } catch {
            guard request == generation, !Task.isCancelled, (error as? RequestScopeError) != .signedOut else { return }
            let current = here == key && here == CampaignInsightKey(env.session, path: path, query: query)
            // A definite refusal, or an answer about something else, leaves no old figures behind.
            if !current || CampaignReadFailure.classify(error) != .transient { clear() }
            if current { issue = CampaignInsightFailure.message(error) }
        }
    }

    private func clear() {
        value = nil
        issue = nil
        loadedAt = nil
    }
}

/// The member, workspace, access and request a report was read for.
struct CampaignInsightKey: Equatable {
    let shell: String
    let owner: WorkspaceOwner?
    let path: String
    let query: String

    @MainActor init(_ session: SessionStore, path: String, query: [String: String?]) {
        shell = session.shellIdentity
        owner = session.workspaceOwner
        self.path = path
        self.query = query.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value ?? "")" }.joined(separator: "&")
    }
}

/// Shared report frame: first-load progress, error with retry, stale notice and pull to refresh.
struct CampaignInsightFrame<Value: Decodable & Sendable, Content: View>: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let path: String
    var query: [String: String?] = [:]
    let load: CampaignInsightLoad<Value>
    @ViewBuilder let content: (Value) -> Content
    @State private var revision = 0

    private struct Key: Equatable {
        var insight: CampaignInsightKey
        var revision: Int
    }

    var body: some View {
        List {
            if let issue = load.issue {
                Section {
                    Label(load.value == nil ? issue : "Couldn't refresh. Showing the last figures loaded.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                    Button("Try again") { revision += 1 }
                }
            }
            if let value = load.value { content(value) }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if load.value == nil, load.issue == nil { ProgressView("Loading") }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Key(insight: CampaignInsightKey(env.session, path: path, query: query), revision: revision)) { await load.load(env, path, query: query) }
        .refreshable(action: pull)
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
    }

    /// The pull, built from sendable values only so it captures nothing of the generic view.
    private var pull: @Sendable () async -> Void {
        let load = load, env = env, path = path, query = query
        return { @MainActor in await load.load(env, path, query: query) }
    }
}

/// Times and counts as the reports say them.
enum CampaignInsightFormat {
    static func count(_ value: Int?) -> String { (value ?? 0).formatted() }

    static func percent(_ part: Int?, of whole: Int?) -> String {
        guard let whole, whole > 0 else { return "–" }
        return (Double(part ?? 0) / Double(whole)).formatted(.percent.precision(.fractionLength(0)))
    }

    /// A server rate already expressed in percent.
    static func rate(_ value: Double?) -> String {
        guard let value else { return "–" }
        return (value / 100).formatted(.percent.precision(.fractionLength(1)))
    }

    /// A moment on `zone`'s clock: the time today, the weekday this week, otherwise the date.
    static func moment(_ date: Date?, in zone: TimeZone) -> String {
        guard let date else { return "" }
        var calendar = Calendar.current
        calendar.timeZone = zone
        var time = Date.FormatStyle(date: .omitted, time: .shortened)
        time.timeZone = zone
        if calendar.isDate(date, inSameDayAs: .now) { return date.formatted(time) }
        var day = Date.FormatStyle().weekday(.abbreviated)
        if abs(date.timeIntervalSinceNow) > 6 * 86_400 { day = day.month(.abbreviated).day() }
        if !calendar.isDate(date, equalTo: .now, toGranularity: .year) { day = day.year() }
        day.timeZone = zone
        return "\(date.formatted(day)) \(date.formatted(time))"
    }

    static func zoneName(_ zone: TimeZone) -> String {
        zone.identifier.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? zone.identifier
    }

    static func duration(minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    static func gap(seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }
}

/// A labelled horizontal share bar that reads as one value to VoiceOver.
struct CampaignShareBar: View {
    let label: String
    let value: Double
    var tint: Color = WTheme.accent

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(WTheme.inkTertiary.opacity(0.2))
                Capsule().fill(tint).frame(width: max(0, min(1, value)) * proxy.size.width)
            }
        }
        .frame(height: 6)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(value.formatted(.percent.precision(.fractionLength(0))))
    }
}

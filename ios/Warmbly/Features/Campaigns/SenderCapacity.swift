import SwiftUI

// MARK: - Models

/// `GET /campaigns/sender-capacity`: one day per mailbox, as the scheduler expects it to go.
struct SenderCapacityReport: Decodable, Sendable {
    var senders: [SenderDay]?
}

struct SenderDay: Decodable, Identifiable, Sendable {
    var id: String
    var email: String?
    var dailyCap: Int?
    var sentToday: Int?
    var remaining: Int?
    var warmupSent: Int?
    var reason: String?
    var campaigns: [SenderDayCampaign]?
    var queue: [SenderDayQueued]?

    enum CodingKeys: String, CodingKey {
        case email, remaining, reason, campaigns, queue
        case id = "account_id"
        case dailyCap = "daily_cap"
        case sentToday = "sent_today"
        case warmupSent = "warmup_sent"
    }
}

struct SenderDayCampaign: Decodable, Identifiable, Sendable {
    var id: String
    var name: String?
    var priority: String?
    var allocationMode: String?
    var allocationWeight: Int?
    var reservedSlots: Int?
    var sentToday: Int?
    var expectedToday: Int?
    /// What the saved settings expect, beside what the previewed ones do.
    var previousExpectedToday: Int?
    var remaining: Int?
    var followUps: Int?
    var reason: String?
    var nextAt: Date?

    enum CodingKeys: String, CodingKey {
        case name, priority, remaining, reason
        case id = "campaign_id"
        case allocationMode = "allocation_mode"
        case allocationWeight = "allocation_weight"
        case reservedSlots = "reserved_slots"
        case sentToday = "sent_today"
        case expectedToday = "expected_today"
        case previousExpectedToday = "previous_expected_today"
        case followUps = "follow_ups"
        case nextAt = "next_at"
    }

    var allocation: SenderAllocation {
        SenderAllocation(priority: priority ?? "normal", mode: allocationMode ?? "smart", weight: allocationWeight ?? 0, slots: reservedSlots ?? 0)
    }

    var after: Int { expectedToday ?? 0 }
    var before: Int { previousExpectedToday ?? after }
}

struct SenderDayQueued: Decodable, Sendable {
    var name: String?
    /// "follow_up" or "new_lead".
    var action: String?
    var at: Date?
}

enum CapacityWords {
    /// A time of day with its zone, since the sender's day may not be the reader's.
    static func time(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute().timeZone())
    }

    static func change(_ before: Int, _ after: Int) -> String {
        before == after ? after.formatted() : "\(before.formatted()) → \(after.formatted())"
    }

    static func spokenChange(_ before: Int, _ after: Int) -> String {
        before == after ? after.formatted() : "from \(before.formatted()) to \(after.formatted())"
    }
}

// MARK: - Feed

/// A forecast read again every minute while its view is on screen; the last answer stays through a failed refresh.
@MainActor
@Observable
final class CapacityFeed<Value: Sendable> {
    private(set) var value: Value?
    private(set) var failed = false
    /// Bumped by Try again; part of the view's task id.
    private(set) var attempt = 0
    @ObservationIgnored private var key: String?

    func retry() {
        failed = false
        attempt += 1
    }

    func follow(_ key: String, session: SessionStore, read: @escaping @MainActor () async throws -> Value) async {
        if self.key != key {
            let first = self.key == nil
            self.key = key
            value = nil
            failed = false
            // A setting still being changed waits for the member to stop.
            if !first { try? await Task.sleep(for: .milliseconds(350)) }
        }
        while !Task.isCancelled {
            guard let owner = session.workspaceOwner else { return }
            do {
                let fresh = try await WorkspaceContext.$owner.withValue(owner) { try await read() }
                guard !Task.isCancelled, self.key == key, owner == session.workspaceOwner else { return }
                value = fresh
                failed = false
            } catch {
                guard !Task.isCancelled, self.key == key else { return }
                switch CampaignReadFailure.classify(error) {
                case .silent: return
                case .revoked:
                    value = nil
                    failed = true
                    return
                case .transient: failed = value == nil
                }
            }
            try? await Task.sleep(for: .seconds(60))
        }
    }
}

/// The quiet line a forecast shows while it is read or can't be.
struct CapacityNotice: View {
    let checking: String
    let unavailable: String
    let failed: Bool
    let retry: () -> Void

    var body: some View {
        if failed {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { problem }
                VStack(alignment: .leading, spacing: 2) { problem }
            }
            .font(.subheadline)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(checking).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var problem: some View {
        Text(unavailable).foregroundStyle(WTheme.inkSecondary)
        Button("Try again", action: retry)
            .buttonStyle(.borderless)
            .frame(minHeight: 32)
    }
}

// MARK: - Campaign forecast

/// What a campaign would send today under `settings`, and what the campaigns sharing its mailboxes gain or lose. An estimate.
struct CampaignCapacityForecast: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    /// Unsaved settings to preview; nil estimates with the saved ones.
    var settings: SenderAllocation?

    @State private var feed = CapacityFeed<SenderCapacityReport>()
    @State private var open: Set<String> = []

    private var access: CampaignAccess { CampaignAccess(session: env.session) }

    private var query: [String: String?] {
        (settings?.query ?? [:]).merging(["campaign_id": campaignID]) { _, new in new }
    }

    private var key: String {
        "\(env.session.shellIdentity)|\(campaignID)|\(settings.map { "\($0)" } ?? "saved")"
    }

    var body: some View {
        if access.view {
            VStack(alignment: .leading, spacing: 12) {
                if access.restricted {
                    Text("Estimates cover only mailboxes and campaigns you can access.")
                        .font(.footnote)
                        .foregroundStyle(WTheme.inkSecondary)
                }
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .task(id: "\(key)|\(feed.attempt)") {
                let api = env.api
                let query = query
                await feed.follow(key, session: env.session) { try await api.get("campaigns/sender-capacity", query: query) }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let report = feed.value {
            let senders = report.senders ?? []
            if senders.isEmpty {
                Text("No sending mailbox is available for this forecast.")
                    .font(.subheadline)
                    .foregroundStyle(WTheme.inkSecondary)
            } else {
                CampaignCapacitySummary(outlook: CampaignCapacityOutlook(senders, campaignID: campaignID))
                Text("Estimates include sent mail. Expand a mailbox to see its queue.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                VStack(spacing: 0) {
                    ForEach(senders) { sender in
                        Hairline()
                        mailbox(sender)
                    }
                }
            }
        } else {
            CapacityNotice(checking: "Checking shared capacity…", unavailable: "Sender forecast unavailable.",
                           failed: feed.failed, retry: feed.retry)
        }
    }

    @ViewBuilder
    private func mailbox(_ sender: SenderDay) -> some View {
        let expanded = open.contains(sender.id)
        let mine = sender.campaigns?.first { $0.id == campaignID }
        Button {
            withAnimation(.snappy) { if expanded { open.remove(sender.id) } else { open.insert(sender.id) } }
        } label: {
            HStack(spacing: 8) {
                Text(sender.email ?? "Mailbox").lineLimit(1).truncationMode(.middle).foregroundStyle(WTheme.ink)
                Spacer(minLength: 8)
                Text(mine.map { "\($0.after.formatted()) today" } ?? "No estimate")
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkSecondary)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WTheme.inkTertiary)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
            .font(.subheadline)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        if expanded {
            VStack(alignment: .leading, spacing: 14) {
                SenderDayUsage(sender: sender)
                ForEach(sender.campaigns ?? []) { row in
                    SenderDayCampaignRow(row: row, focus: campaignID)
                        .padding(row.id == campaignID ? 10 : 0)
                        .background(row.id == campaignID ? WTheme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                SenderDayQueue(queue: sender.queue ?? [])
            }
            .padding(.bottom, 14)
        }
    }
}

/// The campaign's totals across its mailboxes, and every other campaign whose day changes.
struct CampaignCapacityOutlook {
    struct Change: Identifiable {
        let id: String
        let name: String
        var before: Int
        var after: Int
    }

    private(set) var mine: Change?
    private(set) var affected: [Change] = []
    private(set) var next: Date?
    private(set) var reasons: [String] = []

    init(_ senders: [SenderDay], campaignID: String) {
        var order: [String] = []
        var totals: [String: Change] = [:]
        for sender in senders {
            for row in sender.campaigns ?? [] {
                if totals[row.id] == nil {
                    order.append(row.id)
                    totals[row.id] = Change(id: row.id, name: row.name ?? "Campaign", before: 0, after: 0)
                }
                totals[row.id]?.before += row.before
                totals[row.id]?.after += row.after
                guard row.id == campaignID else { continue }
                if let at = row.nextAt { next = next.map { min($0, at) } ?? at }
                let reason = (row.reason ?? "").isEmpty ? sender.reason ?? "" : row.reason ?? ""
                if !reason.isEmpty, !reasons.contains(reason) { reasons.append(reason) }
            }
        }
        mine = totals[campaignID]
        affected = order.compactMap { totals[$0] }.filter { $0.id != campaignID && $0.before != $0.after }
    }
}

private struct CampaignCapacitySummary: View {
    let outlook: CampaignCapacityOutlook

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let mine = outlook.mine {
                let noun = mine.after == 1 ? "email" : "emails"
                Text("\(CapacityWords.change(mine.before, mine.after)) \(noun) expected today")
                    .font(.headline)
                    .monospacedDigit()
                    .foregroundStyle(WTheme.ink)
                    .accessibilityLabel("\(CapacityWords.spokenChange(mine.before, mine.after)) \(noun) expected today")
            } else {
                Text("No estimate for this campaign yet").font(.headline).foregroundStyle(WTheme.ink)
            }
            if let next = outlook.next {
                Text("Next send around \(CapacityWords.time(next))").font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            } else {
                ForEach(outlook.reasons, id: \.self) { Text($0).font(.subheadline).foregroundStyle(WTheme.inkSecondary) }
            }
        }
        if !outlook.affected.isEmpty { impact }
    }

    private var impact: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Impact on shared mailboxes").font(.subheadline.weight(.semibold))
            ForEach(outlook.affected) { row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(row.name)
                    Spacer(minLength: 8)
                    Text("\(CapacityWords.change(row.before, row.after)) today").monospacedDigit()
                }
                .font(.subheadline)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(row.name), \(CapacityWords.spokenChange(row.before, row.after)) today")
            }
        }
        .foregroundStyle(WTheme.accentDeep)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.accentSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - One mailbox

/// Slots used today against the mailbox's cold cap.
struct SenderDayUsage: View {
    let sender: SenderDay

    var body: some View {
        let used = sender.sentToday ?? 0
        let cap = sender.dailyCap ?? 0
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(used.formatted()) of \(cap.formatted()) cold email slots used")
                Spacer(minLength: 8)
                Text("\((sender.remaining ?? 0).formatted()) left").fontWeight(.medium)
            }
            .font(.subheadline)
            .monospacedDigit()
            .foregroundStyle(WTheme.ink)
            ProgressView(value: cap > 0 ? min(1, Double(used) / Double(cap)) : 0)
                .tint(WTheme.accent)
                .accessibilityHidden(true)
            Text("Usage includes sends in progress. Warmup emails (\((sender.warmupSent ?? 0).formatted()) today) use a separate budget. Health and pacing can lower available capacity.")
                .font(.footnote)
                .foregroundStyle(WTheme.inkSecondary)
            if let reason = sender.reason, !reason.isEmpty {
                Text(reason).font(.footnote.weight(.medium)).foregroundStyle(WTheme.ink)
            }
        }
    }
}

struct SenderDayCampaignRow: View {
    let row: SenderDayCampaign
    /// The campaign a forecast is about; its change is shown, and nothing when a mailbox is read on its own.
    var focus: String?

    var body: some View {
        let before = focus == nil ? row.after : row.before
        VStack(alignment: .leading, spacing: 3) {
            Text(row.name ?? "Campaign").font(.subheadline.weight(.medium)).foregroundStyle(WTheme.ink)
            Text("\((row.sentToday ?? 0).formatted()) used · \(CapacityWords.change(before, row.after)) expected")
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
                .accessibilityLabel("\((row.sentToday ?? 0).formatted()) used, \(CapacityWords.spokenChange(before, row.after)) expected")
            Text(row.allocation.label)
            if let left = row.remaining, left > 0 { Text(leftLine(left)).monospacedDigit() }
            if let reason = row.reason, !reason.isEmpty { Text(reason) }
        }
        .font(.footnote)
        .foregroundStyle(WTheme.inkSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func leftLine(_ left: Int) -> String {
        let follow = row.followUps ?? 0
        return ["\(left.formatted()) left", "\(follow.formatted()) \(follow == 1 ? "follow-up" : "follow-ups")",
                row.nextAt.map { "Next around \(CapacityWords.time($0))" }].compactMap { $0 }.joined(separator: " · ")
    }
}

struct SenderDayQueue: View {
    let queue: [SenderDayQueued]
    var titled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if titled {
                Label("Upcoming sends", systemImage: "clock").font(.subheadline.weight(.medium)).foregroundStyle(WTheme.ink)
            }
            if queue.isEmpty {
                Text("No sends queued for today.").foregroundStyle(WTheme.inkSecondary)
            }
            ForEach(Array(queue.enumerated()), id: \.offset) { _, item in
                let follow = item.action == "follow_up"
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 8) {
                        if let at = item.at { Text(CapacityWords.time(at)).monospacedDigit().foregroundStyle(WTheme.ink) }
                        Text(follow ? "Follow-up" : "First email")
                            .fontWeight(.medium)
                            .foregroundStyle(follow ? WTheme.accentDeep : WTheme.ink)
                    }
                    Text(item.name ?? "Campaign").foregroundStyle(WTheme.inkSecondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.footnote)
    }
}

/// One mailbox's day across every campaign that shares it.
struct MailboxCapacityPage: View {
    @Environment(AppEnvironment.self) private var env
    let accountID: String
    let email: String
    @State private var feed = CapacityFeed<SenderCapacityReport>()

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var key: String { "\(env.session.shellIdentity)|\(accountID)" }

    var body: some View {
        List {
            Section {
                Text(email).font(.headline).textSelection(.enabled)
            } footer: {
                Text("Due follow-ups go first. Expected totals include emails already sent. Queue times are estimates."
                     + (access.restricted ? " Only campaigns you can access are shown." : ""))
            }
            content
        }
        .listStyle(.insetGrouped)
        .readableMargins()
        .navigationTitle("Capacity & queue")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { feed.retry() }
        .task(id: "\(key)|\(feed.attempt)") {
            let api = env.api
            let id = accountID
            await feed.follow(key, session: env.session) { try await api.get("campaigns/sender-capacity", query: ["account_id": id]) }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let report = feed.value {
            if let sender = report.senders?.first(where: { $0.id == accountID }) {
                Section("Sender capacity today") { SenderDayUsage(sender: sender).padding(.vertical, 4) }
                campaigns(sender.campaigns ?? [])
                Section("Upcoming sends") { SenderDayQueue(queue: sender.queue ?? [], titled: false).padding(.vertical, 4) }
            } else {
                Section { Text("No forecast for this mailbox yet.").foregroundStyle(WTheme.inkSecondary) }
            }
        } else {
            Section {
                CapacityNotice(checking: "Checking shared capacity…", unavailable: "Sender forecast unavailable.",
                               failed: feed.failed, retry: feed.retry)
            }
        }
    }

    @ViewBuilder
    private func campaigns(_ rows: [SenderDayCampaign]) -> some View {
        if !rows.isEmpty {
            Section("Campaigns") {
                ForEach(rows) { row in
                    if access.restricted {
                        SenderDayCampaignRow(row: row)
                    } else {
                        NavigationLink {
                            FormLinkedRecord(kind: .campaign, id: row.id)
                        } label: {
                            SenderDayCampaignRow(row: row)
                        }
                    }
                }
            }
        }
    }
}

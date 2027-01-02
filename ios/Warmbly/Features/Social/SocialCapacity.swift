import SwiftUI

/// `GET /social/accounts/:id/capacity` (internal/pkg/graphkit/capacity.go); the keys are camelCase there.
struct SocialCapacityReport: Decodable, Sendable {
    struct Action: Decodable, Sendable {
        var type: String
        var dailyLimit: Int?
        var used: Int?
        var remaining: Int?
        var weeklyLimit: Int?
        var weeklyUsed: Int?
    }

    struct CampaignDay: Decodable, Sendable {
        /// "other" for actions no campaign of this workspace ran.
        var campaignId: String
        var name: String?
        var action: String?
        var priority: String?
        var allocationMode: String?
        var allocationWeight: Int?
        var reservedSlots: Int?
        var used: Int?
        var expectedToday: Int?
        var previousExpectedToday: Int?
        var nextAt: Date?
        var reason: String?

        var allocation: SenderAllocation {
            SenderAllocation(priority: priority ?? "normal", mode: allocationMode ?? "smart", weight: allocationWeight ?? 0, slots: reservedSlots ?? 0)
        }

        var after: Int { expectedToday ?? 0 }
        var before: Int { previousExpectedToday ?? after }
        var actionName: String { SocialAccountFacts.actionName(action ?? "") }
    }

    struct Queued: Decodable, Sendable {
        var name: String?
        var action: String?
        var followUp: Bool?
        var at: Date?
    }

    var timezone: String?
    var status: String?
    var actions: [Action]?
    var campaigns: [CampaignDay]?
    var queue: [Queued]?

    /// A time in the sender's own zone, which its limits and hours follow.
    func clock(_ date: Date) -> String {
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day().hour().minute()
        if let zone = TimeZone(identifier: timezone ?? "") { style.timeZone = zone }
        return date.formatted(style)
    }

    var zoneLabel: String { (timezone ?? "").replacingOccurrences(of: "_", with: " ") }
}

/// One social account's day: limits left, the campaigns sharing it and what runs next. An estimate.
struct SocialCapacityPage: View {
    @Environment(AppEnvironment.self) private var env
    let accountID: String
    let name: String
    @State private var feed = CapacityFeed<SocialCapacityReport>()

    /// The route needs manage_emails and view_campaigns across the workspace.
    static func allowed(_ session: SessionStore) -> Bool {
        let access = CampaignAccess(session: session)
        return access.readSocialAccounts && access.view
    }

    private var key: String { "\(env.session.shellIdentity)|\(accountID)" }

    var body: some View {
        List {
            if let report = feed.value {
                limits(report)
                campaigns(report)
                queue(report)
            } else {
                Section {
                    CapacityNotice(checking: "Checking social capacity…", unavailable: "Social forecast unavailable.",
                                   failed: feed.failed, retry: feed.retry)
                }
            }
        }
        .listStyle(.insetGrouped)
        .readableMargins()
        .navigationTitle("Capacity & queue")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { feed.retry() }
        .task(id: "\(key)|\(feed.attempt)") {
            guard Self.allowed(env.session) else { return }
            let api = env.api
            let id = accountID
            await feed.follow(key, session: env.session) { try await api.get("social/accounts/\(id)/capacity") }
        }
    }

    private func limits(_ report: SocialCapacityReport) -> some View {
        Section {
            let actions = report.actions ?? []
            if actions.isEmpty { Text("No action limits available.").foregroundStyle(WTheme.inkSecondary) }
            ForEach(actions, id: \.type) { limit($0) }
        } header: {
            Text(report.zoneLabel.isEmpty ? "Today" : "Today · \(report.zoneLabel)")
        } footer: {
            Text("Estimated use of \(name).")
        }
    }

    private func limit(_ action: SocialCapacityReport.Action) -> some View {
        let used = action.used ?? 0
        let cap = action.dailyLimit ?? 0
        let weekly = action.weeklyLimit ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(SocialAccountFacts.actionName(action.type))
                Spacer(minLength: 8)
                Text("\(used.formatted()) / \(cap.formatted())").monospacedDigit().foregroundStyle(WTheme.ink)
            }
            ProgressView(value: cap > 0 ? min(1, Double(used) / Double(cap)) : 0).tint(WTheme.accent).accessibilityHidden(true)
            Text("\((action.remaining ?? 0).formatted()) left today"
                 + (weekly > 0 ? " · \((action.weeklyUsed ?? 0).formatted()) / \(weekly.formatted()) in 7 days" : ""))
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func campaigns(_ report: SocialCapacityReport) -> some View {
        Section {
            let rows = report.campaigns ?? []
            if rows.isEmpty { Text("No campaigns are using this sender today.").foregroundStyle(WTheme.inkSecondary) }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                if row.campaignId == "other" {
                    campaign(row, report)
                } else {
                    NavigationLink {
                        FormLinkedRecord(kind: .campaign, id: row.campaignId)
                    } label: {
                        campaign(row, report)
                    }
                }
            }
        } header: {
            Text("Campaigns on this sender")
        } footer: {
            Text("Due follow-ups go first. Estimates include actions already used. Limits, replies and pacing can change the queue.")
        }
    }

    private func campaign(_ row: SocialCapacityReport.CampaignDay, _ report: SocialCapacityReport) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.name ?? "Campaign").font(.subheadline.weight(.medium)).foregroundStyle(WTheme.ink)
            Text("\((row.used ?? 0).formatted()) used · \(row.after.formatted()) expected")
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
            Text(row.campaignId == "other" ? row.actionName : "\(row.actionName) · \(row.allocation.label)")
            if let next = row.nextAt { Text("Next around \(report.clock(next))") }
            if let reason = row.reason, !reason.isEmpty { Text(reason) }
        }
        .font(.footnote)
        .foregroundStyle(WTheme.inkSecondary)
        .accessibilityElement(children: .combine)
    }

    private func queue(_ report: SocialCapacityReport) -> some View {
        Section("Upcoming actions") {
            let items = report.queue ?? []
            if items.isEmpty { Text("No upcoming actions scheduled.").foregroundStyle(WTheme.inkSecondary) }
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        if let at = item.at { Text(report.clock(at)).monospacedDigit() }
                        if item.followUp == true { Text("Follow-up").fontWeight(.medium).foregroundStyle(WTheme.accentDeep) }
                    }
                    Text([SocialAccountFacts.actionName(item.action ?? ""), item.name ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .foregroundStyle(WTheme.inkSecondary)
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// What starting a campaign does to one social sender today, for the launch review.
struct SocialLaunchForecast: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let accountID: String
    let name: String
    @State private var feed = CapacityFeed<SocialCapacityReport>()

    private var key: String { "\(env.session.shellIdentity)|\(campaignID)|\(accountID)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.subheadline.weight(.medium)).foregroundStyle(WTheme.ink)
            if let report = feed.value {
                lines(report)
            } else {
                CapacityNotice(checking: "Checking social capacity…", unavailable: "Social forecast unavailable.",
                               failed: feed.failed, retry: feed.retry)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .task(id: "\(key)|\(feed.attempt)") {
            guard SocialCapacityPage.allowed(env.session) else { return }
            let api = env.api
            let path = "social/accounts/\(accountID)/capacity"
            let campaign = campaignID
            await feed.follow(key, session: env.session) { try await api.get(path, query: ["campaign_id": campaign]) }
        }
    }

    @ViewBuilder
    private func lines(_ report: SocialCapacityReport) -> some View {
        let rows = report.campaigns ?? []
        let mine = rows.filter { $0.campaignId == campaignID }
        let affected = rows.filter { $0.campaignId != campaignID && $0.before != $0.after }
        Group {
            if let status = report.status, !status.isEmpty, status != "active" {
                Text("Account \(status.replacingOccurrences(of: "_", with: " ")). Check it before launching.").foregroundStyle(WTheme.warning)
            }
            if mine.isEmpty { Text("No eligible steps expected on this sender today.") }
            ForEach(Array(mine.enumerated()), id: \.offset) { _, row in
                Text("\(row.actionName) · \(row.after.formatted()) expected today").foregroundStyle(WTheme.ink)
                if let next = row.nextAt { Text("Next around \(report.clock(next)) (\(report.zoneLabel))") }
                if let reason = row.reason, !reason.isEmpty { Text(reason) }
            }
            ForEach(Array(affected.enumerated()), id: \.offset) { _, row in
                Text("\(row.name ?? "Campaign") · \(row.actionName) from \(row.before.formatted()) to \(row.after.formatted())")
            }
        }
        .font(.footnote)
        .monospacedDigit()
        .foregroundStyle(WTheme.inkSecondary)
    }
}

import Foundation
import SwiftUI

/// Inbox placement tests and seed choice; reads need VIEW_ANALYTICS, starting and cancelling SEND_CAMPAIGNS.
struct PlacementTestsView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        WorkspaceScreen("Placement tests", .init("placement/overview"), record: Placement.overviewRecord) { page, _ in
            let overview = page.root.object("data")
            if env.session.canAct(.sendCampaigns) {
                let scope = PlacementOverviewScope.key(env.session)
                Section {
                    NavigationLink { PlacementScopedEditor(overview: overview, batch: false, scope: scope) } label: {
                        WorkspaceRow("Test a sender", "Send one copy to each seed inbox and see where it lands", symbol: "paperplane")
                    }
                    NavigationLink { PlacementScopedEditor(overview: overview, batch: true, scope: scope) } label: {
                        WorkspaceRow("Test many senders", "A batch across chosen mailboxes, a campaign or the workspace", symbol: "square.stack")
                    }
                } footer: {
                    Text("Placement tests send real email from your mailboxes and count toward their daily limits.")
                }
            }
            Section("Results") {
                NavigationLink { PlacementHistory(batch: false) } label: { WorkspaceRow("Tests", symbol: "envelope.badge") }
                NavigationLink { PlacementHistory(batch: true) } label: { WorkspaceRow("Batches", symbol: "square.stack.3d.up") }
                NavigationLink { PlacementCoverageView() } label: { WorkspaceRow("Coverage", "How recently your mailboxes were tested", symbol: "checklist") }
                if env.session.can(.viewCampaigns) {
                    NavigationLink { PlacementSeedsView() } label: {
                        WorkspaceRow("Seed inboxes", overview["workspace_seeds"] == nil ? "Mailboxes that receive tests" : "\(Placement.count(overview, "workspace_seeds")) marked as seeds", symbol: "tray.2")
                    }
                }
            }
            PlacementUsageSection(overview: overview)
            Section("Panels") {
                WorkspaceRows(overview.rows("panels"), empty: "No seed panels are configured on this instance.") { panel in
                    PlacementPanelRow(panel: panel)
                }
            }
        }
    }
}

/// The sign-in, member, workspace, access and server an overview, price or receipt was read under.
enum PlacementOverviewScope {
    @MainActor static func key(_ session: SessionStore) -> String {
        guard let owner = session.workspaceOwner, !session.isSwitchingOrganization else { return "" }
        return [String(session.clientPreviewSignIn), owner.userID, owner.orgID, APIClient.originKey(), session.shellIdentity].joined(separator: "|")
    }
}

/// The editor opens only while its overview's price and allowance still belong to the scope on screen.
private struct PlacementScopedEditor: View {
    @Environment(AppEnvironment.self) private var env
    let overview: WorkspaceDocument
    let batch: Bool
    let scope: String

    var body: some View {
        if !scope.isEmpty, PlacementOverviewScope.key(env.session) == scope, env.session.canAct(.sendCampaigns) {
            PlacementEditor(overview: overview, batch: batch)
        } else {
            AppLinkUnavailable(title: "Workspace changed",
                               message: "The price and allowance were read for another workspace, member or role. Go back and open the test again.")
        }
    }
}

extension Placement {
    /// A current read of the overview with the usage and panels the editor prices from.
    static var overviewRecord: WorkspaceRecord {
        WorkspaceRecord("placement overview", presence: nil) { page in
            guard case .object(let data)? = page.root["data"] else { return false }
            return validOverview(data)
        }
    }

    /// A record id as a lowercase UUID, or nil when it is missing or malformed.
    static func uuid(_ record: WorkspaceDocument, _ key: String) -> String? {
        AppLinkParser.uuid(record.text(key))
    }

    /// A dollar amount the server sent as a number, or nil when it is missing or malformed.
    static func amount(_ record: WorkspaceDocument, _ key: String) -> Double? {
        guard case .number(let value) = record[key] else { return nil }
        return NSDecimalNumber(decimal: value).doubleValue
    }
}

/// Opens the campaign's steps read only, when the record names one this member may read.
private struct PlacementCampaignLink: View {
    @Environment(AppEnvironment.self) private var env
    let record: WorkspaceDocument

    var body: some View {
        if let id = Placement.uuid(record, "campaign_id") {
            let route = AppRoute.campaign(id: id, section: .steps)
            if route.allowed(env) {
                AppLinkButton(route) {
                    WorkspaceRow("Show campaign steps", "The sequence this copy came from", symbol: "list.number")
                }
                .accessibilityHint("Opens the campaign's steps. Nothing is sent.")
            }
        }
    }
}

private struct PlacementUsageSection: View {
    let overview: WorkspaceDocument

    var body: some View {
        let usage = overview.object("usage")
        let allowance = Placement.allowance(usage)
        Section {
            if let allowance {
                if let limit = allowance.limit {
                    LabeledContent("Free tests used", value: "\(allowance.used) of \(limit)")
                    switch allowance.price {
                    case .usd(let price) where price > 0:
                        LabeledContent("Each test after that", value: Placement.money(price))
                    case .usd:
                        LabeledContent("Each test after that", value: "Not sold")
                    case .creditsOnly:
                        LabeledContent("Each test after that", value: "Priced in credits, not shown")
                    }
                } else {
                    LabeledContent("Free tests", value: "Not counted")
                }
                if let balance = allowance.balance {
                    LabeledContent("Workspace balance", value: Placement.money(balance))
                }
            } else {
                LabeledContent("Free tests", value: "Couldn't be read")
            }
            if !usage.text("period_end").isEmpty {
                LabeledContent("Resets", value: Placement.date(usage.text("period_end")))
            }
            LabeledContent("Seeds per test", value: Placement.count(overview, "seeds_per_test"))
            LabeledContent("Spacing between copies", value: overview["spacing_seconds"] == nil ? "–" : "\(Placement.count(overview, "spacing_seconds"))s")
        } header: {
            Text("This month")
        } footer: {
            let cloud = overview.rows("panels").contains { $0.text("panel") == "cloud" && $0.flag("available") }
            Text("Tests on your own seed inboxes are never counted. The balance is read-only here." + (cloud ? " The Warmbly Cloud panel counts against the linked Cloud workspace's own tests." : ""))
        }
    }
}

private struct PlacementPanelRow: View {
    let panel: WorkspaceDocument

    var body: some View {
        let key = panel.text("panel")
        DisclosureGroup {
            Text(panel.text("reason", Placement.panelHint[key] ?? "")).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            if panel.flag("metered") { LabeledContent("Counts against the allowance", value: "Yes") }
            ForEach(Array(panel.rows("families").enumerated()), id: \.offset) { _, family in
                LabeledContent(family.text("label", family.text("family")), value: "\(family.int("seeds")) seeds")
            }
        } label: {
            WorkspaceRow(Placement.panel(key), panel.flag("available") ? "\(panel.int("seeds")) seeds" : "Unavailable",
                         symbol: panel.flag("available") ? "checkmark.seal" : "xmark.seal",
                         color: panel.flag("available") ? WTheme.positive : WTheme.inkSecondary)
        }
    }
}

private struct PlacementCoverageView: View {
    var body: some View {
        WorkspaceScreen("Coverage", .init("placement/coverage")) { page, _ in
            let coverage = page.root.object("data")
            Section {
                LabeledContent("Connected sending mailboxes", value: Placement.count(coverage, "mailboxes"))
                LabeledContent("Tested in the last 7 days", value: Placement.count(coverage, "tested_7d"))
                LabeledContent("Tested in the last 30 days", value: Placement.count(coverage, "tested_30d"))
                LabeledContent("Never tested", value: Placement.count(coverage, "never_tested"))
            } footer: {
                Text("A batch with “Only mailboxes untested for” set covers the rest without repeating recent ones.")
            }
        }
    }
}

// MARK: - Seed inboxes

private struct PlacementSeedsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var search = ""
    @State private var show = "all"

    var body: some View {
        WorkspaceScreen("Seed inboxes", .init("placement/seeds")) {
            Section {
                Picker("Show", selection: $show) {
                    Text("All").tag("all")
                    Text("Seeds").tag("seed")
                    Text("Not seeds").tag("other")
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("A seed receives placement tests from your other mailboxes on the “Your seed inboxes” panel. A seed cannot send a test itself.")
            }
        } content: { page, _ in
            let rows = page.rows.filter { row in
                (show == "all" || row.flag("seed") == (show == "seed"))
                    && (search.isEmpty || row.text("email").localizedCaseInsensitiveContains(search))
            }
            Section {
                WorkspaceRows(rows, empty: search.isEmpty ? "No mailboxes here." : "No mailbox matches.") { row in
                    seedRow(row)
                }
            }
        }
        .searchable(text: $search, prompt: "Filter by address")
    }

    @ViewBuilder private func seedRow(_ row: WorkspaceDocument) -> some View {
        let active = row.flag("seed")
        let blocker = row.text("blocker")
        DisclosureGroup {
            LabeledContent("Provider", value: row.text("label", row.text("family")))
            LabeledContent("Connection", value: row.text("status").workspaceLabel)
            if !blocker.isEmpty { Text(blocker).font(.subheadline).foregroundStyle(WTheme.warning) }
            if env.session.canAct(.manageEmails) {
                WorkspaceButton(active ? "Stop using as a seed" : "Use as a seed", symbol: active ? "minus.circle" : "plus.circle",
                                confirmation: active ? "Stop sending placement tests to \(row.text("email"))?"
                                    : "Let placement tests from your other mailboxes land in \(row.text("email"))?") {
                    try await env.api.change(.put, "placement/seeds/\(row.text("email_account_id"))", ["seed": .bool(!active)])
                }
                .disabled(!active && !blocker.isEmpty)
            }
        } label: {
            WorkspaceRow(row.text("email"), row.text("label"), symbol: active ? "checkmark.circle.fill" : "circle",
                         color: active ? WTheme.positive : WTheme.inkSecondary, value: active ? "Seed" : "")
        }
    }
}

// MARK: - History

struct PlacementHistory: View {
    let batch: Bool
    var campaign = ""
    @State private var campaignFilter: [String] = []
    @State private var status = ""
    @State private var search = ""

    private var path: String { batch ? "placement/batches" : "placement/tests" }
    private var statuses: [String] {
        batch ? ["queued", "running", "completed", "completed_with_warnings", "cancelled", "failed"] : ["running", "completed", "cancelled", "failed"]
    }

    var body: some View {
        let chosen = campaign.isEmpty ? campaignFilter.first ?? "" : campaign
        let params = chosen.isEmpty || batch ? [:] : ["campaign_id": chosen]
        let query = WorkspaceQuery(path, query: params)
        WorkspaceScreen(batch ? "Batches" : "Tests", query) {
            Section {
                if !batch && campaign.isEmpty {
                    WorkspaceSelection(title: "Campaign", source: .campaigns, selected: $campaignFilter)
                }
                Picker("Status", selection: $status) {
                    Text("Any").tag("")
                    ForEach(statuses, id: \.self) { Text(Placement.status($0)).tag($0) }
                }
            } footer: {
                if !status.isEmpty || !search.isEmpty { Text("Status and search narrow the results loaded so far.") }
            }
        } content: { page, load in
            let rows = page.rows.filter { row in
                (status.isEmpty || row.text("status") == status)
                    && (search.isEmpty || row.text("subject").localizedCaseInsensitiveContains(search)
                        || row.text("sender_email").localizedCaseInsensitiveContains(search))
            }
            PlacementAutoRefresh(active: page.rows.contains { ["queued", "running"].contains($0.text("status")) },
                                 load: load, query: query)
            Section {
                WorkspaceRows(rows, empty: page.rows.isEmpty ? "No placement \(batch ? "batches" : "tests") yet." : "Nothing matches.") { row in
                    if let id = Placement.uuid(row, "id") {
                        NavigationLink {
                            if batch { PlacementBatchDetail(id: id) } else { PlacementTestDetail(id: id) }
                        } label: { historyRow(row) }
                    } else {
                        historyRow(row)
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Filter by subject or sender")
    }

    private func historyRow(_ row: WorkspaceDocument) -> some View {
        let summary = row.object("summary")
        let who = batch ? "\(row.int("sender_count")) senders" : row.text("sender_email")
        let state = row.text("status")
        let when = batch ? Placement.batchStart(row) : Placement.when(row, "created_at").map { "Started \($0)" } ?? ""
        return WorkspaceRow(row.text("subject", "Placement test"),
                            [who, Placement.statusName(state), when].filter { !$0.isEmpty }.joined(separator: " · "),
                            symbol: batch ? "square.stack" : "envelope", color: Placement.statusColor(state),
                            value: summary.text("inbox_rate").isEmpty ? "" : Placement.rate(summary, "inbox_rate") + " inbox")
    }
}

// MARK: - One test

struct PlacementTestDetail: View {
    @Environment(AppEnvironment.self) private var env
    let id: String

    var body: some View {
        if let id = AppLinkParser.uuid(id) {
            screen(id)
        } else {
            AppLinkUnavailable(title: "Test not found", message: "This link doesn't name a placement test.")
        }
    }

    private func screen(_ id: String) -> some View {
        let query = WorkspaceQuery("placement/tests/\(id)")
        // Content and controls follow only a current read that returned this test.
        return WorkspaceScreen("Placement test", query, record: .nested("placement test", key: "data", id: id, presence: nil)) { page, load in
            let test = page.root.object("data")
            let state = test.text("status")
            PlacementAutoRefresh(active: state == "running", load: load, query: query)
            Section {
                WorkspaceRow(test.text("subject", "Placement test"), test.text("sender_email"),
                             symbol: "envelope", color: Placement.statusColor(state), value: Placement.statusName(state))
                if !test.text("error").isEmpty { Text(test.text("error")).foregroundStyle(WTheme.negative) }
                LabeledContent("Panel", value: Placement.panel(test.text("panel")))
                LabeledContent("Started by", value: Placement.originLabel[test.text("origin")] ?? test.text("origin").workspaceLabel)
                LabeledContent("Delivery", value: Placement.paceLabel[test.text("pace")] ?? test.text("pace").workspaceLabel)
                LabeledContent("Open tracking", value: test.flag("open_tracking") ? "On" : "Off")
                LabeledContent("Link tracking", value: test.flag("link_tracking") ? "On" : "Off")
                LabeledContent("Started", value: Placement.when(test, "created_at") ?? "Unknown")
                if let finished = Placement.when(test, "finished_at") { LabeledContent("Finished", value: finished) }
                if Placement.amount(test, "charged_usd") ?? 0 > 0 { LabeledContent("Charged", value: Placement.usd(test, "charged_usd")) }
                if Placement.amount(test, "refunded_usd") ?? 0 > 0 { LabeledContent("Refunded, no copy was delivered", value: Placement.usd(test, "refunded_usd")) }
                if Placement.amount(test, "charged_usd") ?? 0 > 0, let settled = Placement.when(test, "credits_settled_at") {
                    LabeledContent("Charge settled", value: settled)
                }
                if let batchID = Placement.uuid(test, "batch_id") {
                    NavigationLink { PlacementBatchDetail(id: batchID) } label: {
                        WorkspaceRow("Part of a batch", "Open the batch this test belongs to", symbol: "square.stack")
                    }
                }
                PlacementCampaignLink(record: test)
            }
            Section("Where it landed") { PlacementCounts(counts: test.object("summary")) }
            if !test.rows("families").isEmpty {
                Section("By provider") {
                    ForEach(Array(test.rows("families").enumerated()), id: \.offset) { _, family in
                        NavigationLink {
                            List { Section { PlacementCounts(counts: family.object("counts")) } }
                                .navigationTitle(family.text("label", family.text("family")))
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            WorkspaceRow(family.text("label", family.text("family")), value: Placement.rate(family.object("counts"), "inbox_rate"))
                        }
                    }
                }
            }
            PlacementResultsSection(results: test.rows("results"))
            PlacementCompareSection(test: test)
            PlacementContentSection(content: test.object("content"))
            Section("Message") { DisclosureGroup("Show the copy that was sent") { TemplatePreview(content: test) } }
            if env.session.canAct(.sendCampaigns) && state == "running" {
                Section {
                    PlacementCancelButton(title: "Cancel test", path: "placement/tests/\(id)/cancel",
                                          confirmation: "Stop the copies of “\(test.text("subject", "this test"))” not sent yet? Copies already sent keep being classified.",
                                          finishedCode: "placement_not_running",
                                          finished: "This test had already finished. Its current status is shown.",
                                          load: load, query: query)
                }
            }
        }
    }
}

private struct PlacementResultsSection: View {
    let results: [WorkspaceDocument]
    @State private var folder = ""

    var body: some View {
        if !results.isEmpty {
            let folders = Array(Set(results.map { $0.text("folder") })).sorted()
            Section {
                if folders.count > 1 {
                    Picker("Folder", selection: $folder) {
                        Text("All").tag("")
                        ForEach(folders, id: \.self) { Text(Placement.folder($0)).tag($0) }
                    }
                }
                ForEach(Array(results.filter { folder.isEmpty || $0.text("folder") == folder }.enumerated()), id: \.offset) { _, result in
                    DisclosureGroup {
                        LabeledContent("Provider", value: result.text("family_label", result.text("family")))
                        if let sent = Placement.when(result, "sent_at") {
                            LabeledContent("Sent", value: sent)
                        } else if result.text("folder") == "pending", let scheduled = Placement.when(result, "scheduled_at") {
                            LabeledContent("Sends", value: scheduled)
                        } else if result.text("folder") == "pending" {
                            LabeledContent("Sent", value: "Not yet")
                        }
                        if let found = Placement.when(result, "detected_at") { LabeledContent("Classified", value: found) }
                        if result.flag("late_observation"), let observed = Placement.when(result, "observed_at") {
                            LabeledContent("Observed", value: observed)
                        }
                        PlacementEvidenceRows(evidence: result.object("evidence"))
                        if !result.text("first_folder").isEmpty, result.text("first_folder") != result.text("folder") {
                            LabeledContent("First seen in", value: Placement.folder(result.text("first_folder")))
                        }
                        if result.flag("late_observation") {
                            Text("Observed after the test's timeout\(result.text("first_folder").isEmpty ? "" : ", in \(Placement.folder(result.text("first_folder")))"). It still counts as not observed.")
                                .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                        }
                        if !result.text("error").isEmpty { Text(result.text("error")).font(.subheadline).foregroundStyle(WTheme.negative) }
                    } label: {
                        WorkspaceRow(result.text("seed"), result.text("family_label", result.text("family")),
                                     value: result.text("folder").isEmpty ? "Unknown" : Placement.folder(result.text("folder")))
                    }
                }
            } header: {
                Text("Seed inboxes · \(results.count)")
            } footer: {
                Text("Shared panel addresses are masked.")
            }
        }
    }
}

/// One half of a tracked/untracked comparison, from `compare_group_id` and the `compare` test the server includes.
private struct PlacementCompareSection: View {
    let test: WorkspaceDocument

    private static func tracked(_ test: WorkspaceDocument) -> Bool { test.flag("open_tracking") || test.flag("link_tracking") }

    var body: some View {
        let other = test.object("compare")
        if !test.text("compare_group_id").isEmpty || !other.isEmpty {
            Section {
                LabeledContent("This copy", value: Self.tracked(test) ? "Tracked" : "Untracked")
                if let otherID = Placement.uuid(other, "id") {
                    NavigationLink { PlacementTestDetail(id: otherID) } label: {
                        WorkspaceRow(Self.tracked(other) ? "Tracked copy" : "Untracked copy",
                                     [Placement.statusName(other.text("status")), "The other half of this comparison"].filter { !$0.isEmpty }.joined(separator: " · "),
                                     symbol: "arrow.left.arrow.right", color: Placement.statusColor(other.text("status")),
                                     value: Placement.rate(other.object("summary"), "inbox_rate"))
                    }
                } else {
                    Text("The other half of this comparison isn't available.").font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                }
            } header: {
                Text("Tracking comparison")
            } footer: {
                Text("The same copy went to the same seeds twice, once with tracking and once without.")
            }
        }
    }
}

private struct PlacementContentSection: View {
    let content: WorkspaceDocument

    var body: some View {
        if !content.text("score").isEmpty {
            Section {
                LabeledContent("Content score", value: content.text("score"))
                ForEach(Array(content.rows("issues").enumerated()), id: \.offset) { index, issue in
                    Text(issue.firstText(["message", "detail", "title"], fallback: issue.reportTitle(index)))
                        .font(.subheadline)
                        .foregroundStyle(issue.text("severity") == "error" ? WTheme.negative : WTheme.inkSecondary)
                }
            } header: {
                Text("Copy check")
            }
        }
    }
}

// MARK: - Batches

struct PlacementBatchDetail: View {
    @Environment(AppEnvironment.self) private var env
    let id: String

    var body: some View {
        if let id = AppLinkParser.uuid(id) {
            screen(id)
        } else {
            AppLinkUnavailable(title: "Batch not found", message: "This link doesn't name a placement batch.")
        }
    }

    private func screen(_ id: String) -> some View {
        let query = WorkspaceQuery("placement/batches/\(id)")
        // Content and controls follow only a current read that returned this batch.
        return WorkspaceScreen("Batch", query, record: .nested("placement batch", key: "data", id: id, presence: nil)) { page, load in
            let batch = page.root.object("data")
            let state = batch.text("status")
            let progress = batch.object("progress")
            PlacementAutoRefresh(active: ["queued", "running"].contains(state), load: load, query: query)
            Section {
                WorkspaceRow(batch.text("subject", "Placement batch"), "\(batch.int("sender_count")) senders",
                             symbol: "square.stack", color: Placement.statusColor(state), value: Placement.statusName(state))
                if state == "queued" {
                    Text("Waiting for its turn. No copy has been sent yet.").font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                }
                if !batch.text("error").isEmpty { Text(batch.text("error")).foregroundStyle(WTheme.negative) }
                if progress.int("total") > 0 {
                    ProgressView(value: Double(progress.int("completed") + progress.int("skipped") + progress.int("failed") + progress.int("cancelled")),
                                 total: Double(progress.int("total")))
                }
                ForEach(Placement.senderStatuses.filter { progress.int($0) > 0 }, id: \.self) { key in
                    LabeledContent(Placement.status(key), value: "\(progress.int(key))")
                }
                NavigationLink { PlacementBatchSenders(id: id) } label: { WorkspaceRow("Senders", "Each mailbox's result", symbol: "person.2") }
                PlacementCampaignLink(record: batch)
            }
            Section("Settings") {
                LabeledContent("Panel", value: Placement.panel(batch.text("panel")))
                LabeledContent("Tracking", value: Placement.trackingLabel[batch.text("tracking")] ?? batch.text("tracking").workspaceLabel)
                LabeledContent("Unavailable senders", value: batch.text("on_unavailable") == "defer" ? "Retry later" : "Skip")
                if batch.text("on_unavailable") == "defer", let until = Placement.when(batch, "retry_until") {
                    LabeledContent(["queued", "running"].contains(state) ? "Retries until" : "Retried until", value: until)
                }
                LabeledContent("Matched before sampling", value: "\(batch.object("selection").int("matched"))")
                LabeledContent(batch["started_at"] == nil ? "Created" : "Queued", value: Placement.when(batch, "created_at") ?? "Unknown")
                if let started = Placement.when(batch, "started_at") {
                    LabeledContent("Started", value: started)
                } else if batch["started_at"] != nil {
                    LabeledContent("Started", value: ["queued", "running"].contains(state) ? "Not yet" : state.isEmpty ? "Unknown" : "Never started")
                }
                if let finished = Placement.when(batch, "finished_at") { LabeledContent("Finished", value: finished) }
                if Placement.amount(batch, "max_usd") ?? 0 > 0 {
                    // An omitted spend is unknown, never $0.
                    LabeledContent("Spent", value: Placement.amount(batch, "spent_usd") == nil
                        ? "Not reported of \(Placement.usd(batch, "max_usd"))"
                        : "\(Placement.usd(batch, "spent_usd")) of \(Placement.usd(batch, "max_usd"))")
                }
            }
            Section(batch.object("untracked").isEmpty ? "Where it landed" : "Tracked copy") { PlacementCounts(counts: batch.object("summary")) }
            if !batch.object("untracked").isEmpty {
                Section("Untracked copy") { PlacementCounts(counts: batch.object("untracked")) }
            }
            groups("By sending domain", batch.rows("domains"))
            groups("By sender provider", batch.rows("providers"))
            if !batch.rows("recipients").isEmpty {
                Section("By recipient provider") {
                    ForEach(Array(batch.rows("recipients").enumerated()), id: \.offset) { _, family in
                        countsLink(family.text("label", family.text("family")), "", family.object("counts"))
                    }
                }
            }
            if !batch.rows("matrix").isEmpty {
                Section("Domain by recipient provider") {
                    ForEach(Array(batch.rows("matrix").enumerated()), id: \.offset) { _, row in
                        NavigationLink(row.text("domain")) {
                            List {
                                ForEach(Array(row.rows("recipients").enumerated()), id: \.offset) { _, family in
                                    Section(family.text("label", family.text("family"))) { PlacementCounts(counts: family.object("counts")) }
                                }
                            }
                            .navigationTitle(row.text("domain")).navigationBarTitleDisplayMode(.inline)
                        }
                    }
                }
            }
            PlacementContentSection(content: batch.object("content"))
            if env.session.canAct(.sendCampaigns) && ["queued", "running"].contains(state) {
                Section {
                    PlacementCancelButton(title: "Cancel batch", path: "placement/batches/\(id)/cancel",
                                          confirmation: "Stop “\(batch.text("subject", "this batch"))” for the senders that have not started? Copies already sent keep being classified.",
                                          finishedCode: "placement_batch_not_running",
                                          finished: "This batch had already finished. Its current status is shown.",
                                          load: load, query: query)
                }
            }
        }
    }

    @ViewBuilder private func groups(_ title: String, _ rows: [WorkspaceDocument]) -> some View {
        if !rows.isEmpty {
            Section(title) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, group in
                    countsLink(group.text("label", group.text("key")), "\(group.int("tested")) of \(group.int("senders")) senders tested", group.object("counts"))
                }
            }
        }
    }

    private func countsLink(_ title: String, _ subtitle: String, _ counts: WorkspaceDocument) -> some View {
        NavigationLink {
            List { Section { PlacementCounts(counts: counts) } }
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        } label: {
            WorkspaceRow(title, subtitle, value: Placement.rate(counts, "inbox_rate"))
        }
    }
}

private struct PlacementBatchSenders: View {
    let id: String
    @State private var status = ""
    @State private var sort = "worst"
    @State private var search = ""
    @State private var term = ""

    var body: some View {
        var params = ["sort": sort]
        if !status.isEmpty { params["status"] = status }
        if !term.isEmpty { params["q"] = term }
        return WorkspaceScreen("Senders", .init("placement/batches/\(id)/senders", query: params)) {
            Section {
                Picker("Status", selection: $status) {
                    Text("Any").tag("")
                    ForEach(Placement.senderStatuses, id: \.self) { Text(Placement.status($0)).tag($0) }
                }
                Picker("Sort", selection: $sort) {
                    ForEach(Placement.senderSorts, id: \.0) { Text($0.1).tag($0.0) }
                }
            }
        } content: { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "No matching senders.") { row in
                    senderRow(row)
                }
            }
        }
        .searchable(text: $search, prompt: "Search senders")
        .task(id: search) {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            term = search.trimmedField
        }
    }

    private func senderRow(_ row: WorkspaceDocument) -> some View {
        let state = row.text("status")
        return DisclosureGroup {
            if !row.text("detail").isEmpty { Text(row.text("detail")).font(.subheadline).foregroundStyle(WTheme.warning) }
            PlacementCounts(counts: row.object("summary"))
            if row.int("attempts") > 0 { LabeledContent("Attempts", value: "\(row.int("attempts"))") }
            if state == "deferred", let next = Placement.when(row, "next_attempt_at") { LabeledContent("Next try", value: next) }
            if let started = Placement.when(row, "started_at") { LabeledContent("Started", value: started) }
            if let finished = Placement.when(row, "finished_at") { LabeledContent("Finished", value: finished) }
            let tests = row.strings("test_ids")
            ForEach(Array(tests.enumerated()), id: \.offset) { index, raw in
                if let testID = AppLinkParser.uuid(raw) {
                    NavigationLink(tests.count > 1 ? (index == 0 ? "Untracked test" : "Tracked test") : "Open test") {
                        PlacementTestDetail(id: testID)
                    }
                }
            }
        } label: {
            WorkspaceRow(row.text("sender_email"), row.text("sender_family_label", row.text("sender_domain")),
                         color: Placement.statusColor(state),
                         value: row.object("summary").text("inbox_rate").isEmpty ? Placement.statusName(state) : Placement.rate(row.object("summary"), "inbox_rate"))
        }
    }
}

// MARK: - Shared pieces

extension Placement {
    /// A server timestamp, or nil when it is missing, null or Go's zero time.
    static func when(_ record: WorkspaceDocument, _ key: String) -> String? {
        let raw = record.text(key)
        guard !raw.isEmpty, !raw.hasPrefix("0001-") else { return nil }
        return date(raw)
    }

    static func statusName(_ key: String) -> String { key.isEmpty ? "Unknown" : status(key) }

    /// When a batch began, or when it was queued if it has not started; an older payload without started_at says Created.
    static func batchStart(_ batch: WorkspaceDocument) -> String {
        if let started = when(batch, "started_at") { return "Started \(started)" }
        guard let created = when(batch, "created_at") else { return "" }
        return batch["started_at"] == nil ? "Created \(created)" : "Queued \(created)"
    }
}

/// The authentication results the seed's server recorded for one copy, when it recorded any.
private struct PlacementEvidenceRows: View {
    let evidence: WorkspaceDocument

    var body: some View {
        if !evidence.isEmpty, evidence.text("source") != "unavailable" {
            let titles = ["spf": "SPF", "dkim": "DKIM", "dmarc": "DMARC", "alignment": "Alignment", "tls": "TLS"]
            ForEach(["spf", "dkim", "dmarc", "alignment", "tls"].filter { !evidence.text($0).isEmpty && evidence.text($0) != "unknown" }, id: \.self) { key in
                LabeledContent(titles[key] ?? key, value: evidence.text(key).workspaceLabel)
            }
        }
    }
}

/// Cancels the test or batch on screen, then reads its status back, also when the reply was lost or refused.
private struct PlacementCancelButton: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let path: String
    let confirmation: String
    let finishedCode: String
    let finished: String
    let load: WorkspaceLoad
    let query: WorkspaceQuery

    var body: some View {
        WorkspaceButton(title, symbol: "stop.circle", destructive: true, confirmation: confirmation) {
            do {
                try await env.api.change(.post, path)
            } catch let failure as APIError where failure.code == "reauth_required" {
                throw failure
            } catch let scope as RequestScopeError {
                throw scope
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The server may have stopped it before the reply was lost, so show what it says now.
                await load.refresh(env.api, query, owner: WorkspaceContext.owner, access: env.session.shellIdentity)
                if (error as? APIError)?.code == finishedCode { throw WorkspaceIssue(finished) }
                if load.issue == nil, load.page?.root.object("data").text("status") == "cancelled" { return }
                throw error
            }
        }
    }
}

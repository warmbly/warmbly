import Charts
import SwiftUI

// Mailbox detail sections for history and operation (warmup, diagnostics, Cloud); writes go through the detail's WorkspaceAction.

// MARK: - Warmup history

/// `GET /analytics/warmup?email_id=` over 7, 30 or 90 UTC days: sends against the plan, replies and verified arrivals.
struct MailboxWarmupHistorySection: View {
    let store: MailboxDetailStore

    @Environment(AppEnvironment.self) private var env

    private static let spans = [7, 30, 90]

    var body: some View {
        Section {
            if !store.access.history {
                MailboxNote(text: deniedText, symbol: "lock")
            } else {
                Picker("Range", selection: Binding(
                    get: { store.historyDays },
                    set: { days in Task { await store.loadHistory(env.api, days: days) } }
                )) {
                    ForEach(Self.spans, id: \.self) { Text("\($0) days").tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowSeparator(.hidden)

                if let issue = store.historyIssue, store.history == nil {
                    VStack(alignment: .leading, spacing: 8) {
                        MailboxNote(text: issue, tone: .amber, symbol: "exclamationmark.triangle")
                        Button("Try again") { Task { await store.loadHistory(env.api) } }
                            .buttonStyle(OutlineButtonStyle(size: .small))
                    }
                } else if let history = store.history {
                    summaryRows(history)
                    chart(history)
                } else {
                    HStack { Spacer(); ProgressView(); Spacer() }
                }
                NavigationLink {
                    WarmupPlacementView(initialMailboxID: store.account.id)
                } label: {
                    Label("Where warmup mail landed", systemImage: "tray.2")
                        .font(.system(size: 15))
                }
            }
        } header: {
            EyebrowLabel("Warmup history")
        }
    }

    private var deniedText: String {
        env.session.restricted
            ? "Warmup history and placement read the whole workspace's analytics, which your access doesn't include."
            : "Warmup history and placement need the View analytics permission."
    }

    @ViewBuilder
    private func summaryRows(_ history: MailboxWarmupHistory) -> some View {
        let s = history.summary
        HStack(spacing: 0) {
            stat("\(s?.totalSent ?? 0)", "Sent")
            divider
            stat(s?.totalReceived.map { "\($0)" } ?? "–", "Received")
            divider
            stat("\(s?.totalReplied ?? 0)", "Replies")
        }
        .padding(.vertical, 6)
        if let rate = s?.replyRate, (s?.totalSent ?? 0) > 0 {
            MailboxFactRow(label: "Reply rate", value: "\(Self.percent(rate))")
        }
        if let progress = s?.targetProgress, progress > 0 {
            MailboxFactRow(label: "Sent of planned", value: "\(Self.percent(progress))")
        }
        if let days = s?.daysActive {
            MailboxFactRow(label: "Days with a plan", value: "\(days) of \(store.historyDays)")
        }
        if let sent = s?.totalSent, let received = s?.totalReceived, sent >= 20, received * 4 < sent {
            MailboxNote(
                text: "Partners wrote back far less than this mailbox sent. The pool favours mailboxes that are owed mail, so this should even out over a few days.",
                tone: .amber, symbol: "arrow.left.arrow.right"
            )
        }
    }

    private var divider: some View {
        Rectangle().fill(WTheme.hairline).frame(width: 1).padding(.trailing, 14)
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(WFont.meta(10, weight: .medium))
                .foregroundStyle(WTheme.inkTertiary)
            Text(value)
                .font(.system(size: 22))
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
                .contentTransition(.numericText())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func chart(_ history: MailboxWarmupHistory) -> some View {
        let days = (history.dailyStats ?? []).compactMap { day in day.day.map { (date: $0, stat: day) } }
        if days.isEmpty {
            MailboxNote(text: "No warmup was planned or sent in this range.")
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Chart {
                    ForEach(days, id: \.date) { entry in
                        BarMark(
                            x: .value("Day", entry.date, unit: .day),
                            y: .value("Sent", entry.stat.emailsSent ?? 0)
                        )
                        .foregroundStyle(by: .value("Series", "Sent"))
                        if let target = entry.stat.targetVolume, target > 0 {
                            LineMark(
                                x: .value("Day", entry.date, unit: .day),
                                y: .value("Planned", target)
                            )
                            .foregroundStyle(by: .value("Series", "Planned"))
                            .interpolationMethod(.stepCenter)
                        }
                        if let received = entry.stat.emailsReceived {
                            PointMark(
                                x: .value("Day", entry.date, unit: .day),
                                y: .value("Received", received)
                            )
                            .foregroundStyle(by: .value("Series", "Received"))
                            .symbolSize(18)
                        }
                    }
                }
                .chartForegroundStyleScale([
                    "Sent": Tone.orange.color,
                    "Planned": WTheme.inkTertiary,
                    "Received": WTheme.accent,
                ])
                .chartLegend(position: .bottom, alignment: .leading)
                .frame(height: 170)
                .accessibilityLabel("Warmup sends per day against the plan, with arrivals")
                Text("Days are UTC. Received counts warmup mail this mailbox verified on arrival.")
                    .font(.system(size: 12))
                    .foregroundStyle(WTheme.inkTertiary)
            }
            .padding(.vertical, 6)
        }
    }

    static func percent(_ value: Double) -> String {
        (value / 100).formatted(.percent.precision(.fractionLength(0...1)))
    }
}

// MARK: - Partner diversity

/// Who this mailbox exchanged warmup with over seven days, from its pool standing.
struct MailboxPartnerDiversityRows: View {
    let health: MailboxWarmupHealth

    var body: some View {
        let mailboxes = health.partnerMailboxes7d ?? 0
        let organizations = health.partnerOrganizations7d ?? 0
        if mailboxes > 0 || (health.received7d ?? 0) > 0 {
            MailboxFactRow(label: "Sent to, 7 days", value: "\(mailboxes) partner\(mailboxes == 1 ? "" : "s"), \(health.partnerDomains7d ?? 0) domains, \(organizations) workspaces")
            if let received = health.received7d {
                let senders = health.senders7d ?? 0
                MailboxFactRow(label: "Received, 7 days", value: "\(received) from \(senders) partner\(senders == 1 ? "" : "s")")
            }
            if mailboxes > 1, organizations == 1 {
                MailboxNote(text: "Every partner this week was in a single workspace. Warmup builds the most reputation across many workspaces and domains.", tone: .amber, symbol: "person.2")
            }
            if let received = health.received7d, mailboxes >= 5, received * 4 < mailboxes {
                MailboxNote(text: "This mailbox is writing to far more partners than are writing back. The pool favours it on every draw, so the numbers should even out over the next few days.", tone: .amber, symbol: "arrow.left.arrow.right")
            }
        }
    }
}

// MARK: - Diagnostic participation

/// Diagnostic traffic participation and shared send caps; for a Cloud-warmed mailbox the section only explains that Cloud keeps them.
struct MailboxParticipationSection: View {
    let store: MailboxDetailStore
    let action: WorkspaceAction
    let canManage: Bool

    @State private var editing = false

    private var account: EmailAccount { store.account }

    var body: some View {
        Section {
            if store.warmupOwner == .settling {
                MailboxNote(text: store.settlingReason ?? "Warmbly Cloud is still settling this mailbox.", tone: .amber, symbol: "hourglass")
            } else if store.isCloudManaged {
                MailboxNote(text: "Warmbly Cloud warms this mailbox, so it keeps its participation and caps. Change them from its Warmbly Cloud page.", symbol: "cloud")
            } else {
                Button {
                    editing = true
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Diagnostic participation")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(WTheme.ink)
                            Text(MailboxParticipation.summary(account))
                                .font(.system(size: 13))
                                .foregroundStyle(WTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if canManage {
                            Text("Edit").font(.system(size: 13.5, weight: .medium)).foregroundStyle(WTheme.ink)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canManage)
                if let shared = account.sharedDailyLimit, shared > 0 {
                    MailboxFactRow(label: "Shared daily limit", value: "\(shared) a day")
                }
                if let rolling = account.rollingRecipientLimit, rolling > 0 {
                    MailboxFactRow(label: "Recipients in 24 hours", value: "\(rolling)")
                }
            }
        } header: {
            EyebrowLabel("Participation")
        }
        .sheet(isPresented: $editing) {
            MailboxParticipationSheet(store: store)
        }
    }
}

enum MailboxParticipation {
    static func summary(_ account: EmailAccount) -> String {
        switch account.testMode {
        case "diagnostic":
            let send = account.testSendEnabled == true
            let receive = account.testReceiveEnabled == true
            if send && receive { return "Disclosed diagnostics, sending and receiving." }
            if send { return "Disclosed diagnostics, sending only." }
            if receive { return "Disclosed diagnostics, receiving only." }
            return "Disclosed diagnostics, with sending and receiving both off."
        case "off":
            return "Off: no diagnostic sends or receipts."
        default:
            return "Legacy participation, unchanged until you choose a mode."
        }
    }
}

/// Explicit save, like the web form: nothing is written until Save, and a refusal keeps the draft open.
struct MailboxParticipationSheet: View {
    let store: MailboxDetailStore

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var mode = "legacy"
    @State private var send = false
    @State private var receive = false
    @State private var shared = 0
    @State private var rolling = 0
    @State private var seeded = false
    /// Its own action, so a refusal or a sign-in prompt shows over this sheet.
    @State private var action = WorkspaceAction()

    private var account: EmailAccount { store.account }
    private var wasLegacy: Bool { account.testMode == nil || account.testMode == "legacy" }

    private var changed: Bool {
        guard seeded else { return false }
        return mode != (account.testMode ?? "legacy")
            || send != (account.testSendEnabled ?? false)
            || receive != (account.testReceiveEnabled ?? false)
            || shared != (account.sharedDailyLimit ?? 0)
            || rolling != (account.rollingRecipientLimit ?? 0)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Mode", selection: $mode) {
                        if wasLegacy {
                            Text("Legacy (unchanged)").tag("legacy")
                        }
                        Text("Disclosed automated diagnostics").tag("diagnostic")
                        Text("Off").tag("off")
                    }
                    .onChange(of: mode) { _, _ in
                        send = false
                        receive = false
                    }
                    if mode == "diagnostic" {
                        Toggle("Allow diagnostic sending and replies", isOn: $send)
                        Toggle("Allow receiving tests and automated mailbox actions", isOn: $receive)
                    }
                } footer: {
                    Text("Sending also requires an active schedule and sender role. Receiving also requires warmup to be on; a paused mailbox receives nothing. Receiving allows automated spam rescue, reads, importance and stars or flags where supported. Receive-only does not authorize replies. Actions are probabilistic, not human engagement or a guaranteed reputation improvement. Off also stops placement tests, not campaign mail.")
                }
                Section {
                    // No upper bound on the server beyond the column type (Postgres integer).
                    PreciseIntegerField(title: "Shared daily send limit", state: .whole(shared), range: 0...Int(Int32.max), unit: "a day",
                                        format: { $0 == 0 ? "Configured caps" : "\($0.formatted()) a day" }, steps: [1, 10, 100],
                                        shortcuts: [PreciseIntegerShortcut(label: "Use configured caps", value: 0)]) {
                        if let n = $0 { shared = n }
                    }
                    PreciseIntegerField(title: "Recipients in 24 hours", state: .whole(rolling), range: 0...Int(Int32.max), unit: "recipients",
                                        format: { $0 == 0 ? "Configured caps" : "\($0.formatted()) recipients" }, steps: [1, 10, 100],
                                        shortcuts: [PreciseIntegerShortcut(label: "Use configured caps", value: 0)]) {
                        if let n = $0 { rolling = n }
                    }
                } footer: {
                    Text("The shared limit counts every send type from this mailbox. The recipient limit counts To, CC and BCC over a rolling 24 hours. 0 uses the configured caps.")
                }
            }
            .navigationTitle("Participation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!changed || action.busy)
                }
            }
            .interactiveDismissDisabled(changed)
        }
        .workspaceAction(action)
        .onAppear {
            guard !seeded else { return }
            mode = account.testMode ?? "legacy"
            send = account.testSendEnabled ?? false
            receive = account.testReceiveEnabled ?? false
            shared = account.sharedDailyLimit ?? 0
            rolling = account.rollingRecipientLimit ?? 0
            seeded = true
        }
    }

    private func save() {
        var body = MailboxParticipationBody()
        if mode != (account.testMode ?? "legacy"), mode != "legacy" { body.testMode = mode }
        if mode == "diagnostic" || body.testMode != nil {
            body.testSendEnabled = mode == "diagnostic" ? send : false
            body.testReceiveEnabled = mode == "diagnostic" ? receive : false
        }
        if shared != (account.sharedDailyLimit ?? 0) { body.sharedDailyLimit = shared }
        if rolling != (account.rollingRecipientLimit ?? 0) { body.rollingRecipientLimit = rolling }
        action.run({
            try await store.setParticipation(env.api, body)
            dismiss()
        }, in: env.session.currentOrgID)
    }
}

// MARK: - Warmbly Cloud

/// How Cloud handles this mailbox on a self-hosted server, with Cloud's last reported settings and a re-read.
struct MailboxCloudSection: View {
    let store: MailboxDetailStore

    @Environment(AppEnvironment.self) private var env
    @State private var refreshing = false

    var body: some View {
        switch store.cloudOwnership {
        case .notApplicable:
            EmptyView()
        case .hidden:
            if store.access.selfHosted == true {
                Section {
                    MailboxNote(text: "Whether Warmbly Cloud warms this mailbox is shown to members who can manage mailboxes.", symbol: "lock")
                } header: { EyebrowLabel("Warmbly Cloud") }
            }
        case .checking:
            Section {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Checking Warmbly Cloud…").font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary)
                }
                .frame(minHeight: 44)
            } header: { EyebrowLabel("Warmbly Cloud") }
        case .unknown(let message):
            Section {
                MailboxNote(text: "Warmbly couldn't tell whether Warmbly Cloud warms this mailbox, so warmup changes and disconnecting wait. \(message)", tone: .amber, symbol: "exclamationmark.triangle")
                refreshButton
            } header: { EyebrowLabel("Warmbly Cloud") }
        case .local(let row):
            Section {
                MailboxFactRow(label: "Warmup runs", value: "On this server")
                if let row {
                    if row.text("enrollment_state") == "pending_remove" {
                        MailboxNote(text: "Its removal from Warmbly Cloud is still finishing.", tone: .amber, symbol: "hourglass")
                    }
                    NavigationLink {
                        CloudLinkMailboxDetailView(row: row)
                    } label: {
                        Label("Warm it in Warmbly Cloud", systemImage: "cloud").font(.system(size: 15)).frame(minHeight: 44)
                    }
                } else {
                    MailboxNote(text: "This workspace isn't linked to Warmbly Cloud.", symbol: "cloud")
                }
            } header: { EyebrowLabel("Warmbly Cloud") }
        case .cloud(let row):
            cloudSection(row)
        }
    }

    @ViewBuilder
    private func cloudSection(_ row: WorkspaceDocument) -> some View {
        let settings = row.object("cloud").object("settings")
        let observed = MailboxCloudLink.date(row.text("settings_observed_at"))
        let activity = CloudWarmupActivity(row)
        Section {
            MailboxFactRow(label: "Warmup", value: pendingNote(activity) == nil ? "In Warmbly Cloud" : activity.title)
            MailboxFactRow(label: "State", value: CloudLinkMailboxDetailView.state(row))
            if let note = pendingNote(activity) {
                MailboxNote(text: note, tone: .amber, symbol: activity == .needsCredential ? "server.rack" : "hourglass")
            }
            if row.flag("managed") {
                MailboxNote(text: "It signs in through Warmbly Cloud's app, so reconnecting happens through Cloud too.", symbol: "key")
            }
            if store.cloudLink?.reachable == false {
                MailboxNote(text: "Warmbly Cloud can't be reached right now. What's shown is its last report, and changes can't be saved until it answers.\(store.cloudLink?.error.isEmpty == false ? " \(store.cloudLink?.error ?? "")" : "")", tone: .amber, symbol: "wifi.exclamationmark")
            }
            if let observed {
                MailboxFactRow(label: "Settings reported", value: WFormat.relative(observed))
                if Date.now.timeIntervalSince(observed) > MailboxCloudLink.staleAfter {
                    MailboxNote(text: "Cloud last reported these settings a while ago, so they may be out of date.", tone: .amber, symbol: "clock.arrow.circlepath")
                }
            } else {
                MailboxNote(text: "Cloud hasn't reported this mailbox's settings yet.", symbol: "clock")
            }
            if !settings.isEmpty, !settings.text("start_time").isEmpty {
                MailboxFactRow(label: "Cloud ramp", value: "\(settings.int("base")) to \(settings.int("max")) a day, +\(settings.int("increase")) daily")
                MailboxFactRow(label: "Cloud reply rate", value: settings.int("reply_rate") == 0 ? "Off" : "\(settings.int("reply_rate"))%")
                MailboxFactRow(label: "Cloud window", value: cloudWindow(settings))
                if !settings.text("timezone").isEmpty {
                    MailboxFactRow(label: "Cloud clock", value: settings.text("timezone"))
                }
            }
            if let read = store.cloudLink?.readAt {
                Text("Checked \(WFormat.relative(read))").font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary)
            }
            refreshButton
            NavigationLink {
                CloudLinkMailboxDetailView(row: row)
            } label: {
                Label("Manage in Warmbly Cloud", systemImage: "cloud").font(.system(size: 15)).frame(minHeight: 44)
            }
        } header: {
            EyebrowLabel("Warmbly Cloud")
        }
    }

    /// Neither Cloud nor this server warms it while one of these is pending; removal is checked first.
    private func pendingNote(_ activity: CloudWarmupActivity) -> String? {
        switch activity {
        case .removing:
            "Its removal from Warmbly Cloud is still finishing, so warmup changes are unavailable until it's confirmed. Check Warmbly Cloud again in a moment."
        case .connecting:
            "Its enrollment in Warmbly Cloud is still finishing, so warmup changes are unavailable until it's confirmed. Check Warmbly Cloud again in a moment."
        case .needsCredential:
            "Cloud keeps this mailbox out of warmup until it holds its credential, which stayed on this server. Pausing and resuming are unavailable until Cloud confirms it holds it. Manage in Warmbly Cloud shows how to hand it over. Then check Warmbly Cloud again."
        default:
            nil
        }
    }

    private func cloudWindow(_ settings: WorkspaceDocument) -> String {
        let start = MailboxWarmupSchedule.minutes(settings.text("start_time")).map(MailboxWarmupSchedule.text) ?? "?"
        let end = MailboxWarmupSchedule.minutes(settings.text("end_time")).map(MailboxWarmupSchedule.text) ?? "?"
        let days = settings.int("days")
        return "\(start) to \(end), \(MailboxWarmupSchedule.label(days == 0 ? MailboxWarmupSchedule.everyDay : days))"
    }

    private var refreshButton: some View {
        Button {
            guard !refreshing else { return }
            refreshing = true
            Task {
                await store.loadCloud(env.api)
                await store.loadAccount(env.api)
                refreshing = false
            }
        } label: {
            HStack(spacing: 8) {
                if refreshing { ProgressView().controlSize(.small) }
                Text(refreshing ? "Checking…" : "Check Warmbly Cloud again")
            }
            .frame(minHeight: 44)
        }
        .disabled(refreshing)
    }
}

// MARK: - Opening a mailbox by id

/// Reads one connected mailbox (`GET /emails/:id`) in the workspace it was opened from, then shows its detail.
struct ConnectedMailboxDestination: View {
    let id: String

    @Environment(AppEnvironment.self) private var env
    @State private var account: EmailAccount?
    @State private var issue: String?
    @State private var openedFor: WorkspaceOwner?

    var body: some View {
        Group {
            if let account, openedFor == env.session.workspaceOwner {
                MailboxDetailView(account: account)
            } else if let issue {
                ContentUnavailableView {
                    Label("Couldn't open the mailbox", systemImage: "envelope.badge")
                } description: {
                    Text(issue)
                } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView()
            }
        }
        .task(id: env.session.workspaceOwner) { await load() }
    }

    private func load() async {
        guard env.session.can(.viewCampaigns) else {
            issue = "Opening a connected mailbox needs the View campaigns permission in this workspace."
            return
        }
        guard let owner = env.session.workspaceOwner else { return }
        issue = nil
        do {
            let row: EmailAccount = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("emails/\(id)") }
            guard owner == env.session.workspaceOwner else { return }
            openedFor = owner
            account = row
        } catch is CancellationError {
            return
        } catch {
            guard owner == env.session.workspaceOwner else { return }
            account = nil
            issue = (error as? APIError)?.httpStatusForMailbox == 404
                ? "It is no longer connected in this workspace."
                : error.localizedDescription
        }
    }
}

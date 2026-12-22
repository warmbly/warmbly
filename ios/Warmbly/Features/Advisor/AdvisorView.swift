import Combine
import Foundation
import SwiftUI

/// Advisor severities, highest first (`models.AdvisorSeverity`).
enum AdvisorSeverity: String, CaseIterable {
    case critical, high, medium, low

    var color: Color {
        switch self {
        case .critical: WTheme.negative
        case .high: .orange
        case .medium: WTheme.warning
        case .low: WTheme.inkSecondary
        }
    }

    var symbol: String {
        switch self {
        case .critical: "exclamationmark.octagon.fill"
        case .high: "exclamationmark.triangle.fill"
        case .medium: "exclamationmark.circle"
        case .low: "info.circle"
        }
    }

    var title: String { rawValue.workspaceLabel }

    static func of(_ raw: String) -> Self { Self(rawValue: raw) ?? .low }
}

enum AdvisorFilter: String, CaseIterable, Identifiable {
    case open, snoozed, dismissed, applied, resolved

    var id: String { rawValue }
    var title: String { rawValue.workspaceLabel }
}

let advisorCategories = ["deliverability", "mailbox", "warmup", "campaign", "copy", "list"]

/// The pages a finding is shown on (`models.AdvisorSurface`).
enum AdvisorSurfaceFilter: String, CaseIterable, Identifiable {
    case campaigns, emails, deliverability, contacts, analytics, settings

    var id: String { rawValue }
    var title: String { self == .emails ? "Mailboxes" : rawValue.workspaceLabel }

    static func title(_ raw: String) -> String { Self(rawValue: raw)?.title ?? raw.workspaceLabel }
}

/// One-tap fixes: campaign or mailbox settings the server can apply and undo; anything else is advice only.
enum AdvisorFixTools {
    static let permissions: [String: OrgPermissions] = [
        "update_campaign": .manageCampaigns,
        "update_mailbox": .manageEmails,
        "set_mailbox_warmup": .manageEmails,
        "set_mailbox_send_hold": .manageEmails,
    ]

    static func supported(_ tool: String) -> Bool { permissions[tool] != nil }

    @MainActor static func allowed(_ tool: String, _ session: SessionStore) -> Bool {
        guard let permission = permissions[tool] else { return false }
        return !session.restricted && session.canAct(permission)
    }
}

/// The server's list holds at most this many, with no further pages.
private let advisorListCap = 200

struct AdvisorView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var loaded: (query: Query, rows: [WorkspaceDocument])?
    @State private var summary: (owner: WorkspaceOwner, doc: WorkspaceDocument)?
    @State private var summaryProblem = false
    @State private var issue: String?
    @State private var refused = false
    @State private var status = AdvisorFilter.open
    @State private var category = ""
    @State private var surface = ""
    @State private var severity: AdvisorSeverity?
    @State private var revision = 0
    @State private var generation = 0
    @State private var action = WorkspaceAction()
    @State private var showingSettings = false
    /// Settings as last read for this member and workspace; nil until then or when they can't be read.
    @State private var settings: (owner: WorkspaceOwner, doc: WorkspaceDocument)?

    fileprivate struct Query: Equatable { let status: AdvisorFilter; let category: String; let surface: String; let owner: WorkspaceOwner? }

    private struct Key: Equatable { let query: Query; let revision: Int }

    private var query: Query { Query(status: status, category: category, surface: surface, owner: env.session.workspaceOwner) }
    private var owner: WorkspaceOwner? { env.session.workspaceOwner }

    /// Rows for the filters on screen only; a different query shows nothing until it is read.
    private var findings: [WorkspaceDocument]? {
        guard let loaded, loaded.query == query else { return nil }
        guard let severity else { return loaded.rows }
        return loaded.rows.filter { AdvisorSeverity.of($0.text("severity")) == severity }
    }

    private var currentSummary: WorkspaceDocument? { summary.flatMap { $0.owner == owner ? $0.doc : nil } }
    private var currentSettings: WorkspaceDocument? { settings.flatMap { $0.owner == owner ? $0.doc : nil } }

    var body: some View {
        if !env.session.canReadAdvisor {
            ContentUnavailableView("No access to the Advisor", systemImage: "lock",
                                   description: Text(env.session.restricted
                                       ? "The Advisor reviews the whole workspace, which your access doesn't include."
                                       : "Recommendations need the View analytics permission."))
                .navigationTitle("Advisor")
        } else {
            list
        }
    }

    private var list: some View {
        List {
            if refused {
                Section {
                    Label("The Advisor isn't available to you in this workspace.", systemImage: "lock").foregroundStyle(.secondary)
                    Button("Try again") { revision += 1 }
                }
            }
            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { revision += 1 }
                } footer: {
                    if findings != nil { Text("Showing what was last read for these filters.") }
                }
            }
            if let settings = currentSettings, !settings.flag("enabled", true) {
                Section {
                    Label("Recommendations are off for this workspace.", systemImage: "lightbulb.slash")
                        .foregroundStyle(.secondary)
                    Button("Advisor settings") { showingSettings = true }
                }
            } else if let settings = currentSettings, settings.strings("muted_categories").count + settings.strings("muted_detectors").count > 0 {
                Section {
                    Button { showingSettings = true } label: {
                        Label("Some categories or checks are muted", systemImage: "bell.slash")
                            .font(.subheadline)
                    }
                }
            }
            if let summary = currentSummary {
                AdvisorSummarySection(summary: summary) { picked in
                    surface = picked
                    status = .open
                }
            } else if summaryProblem && !refused {
                Section {
                    Label("The workspace health score couldn't be read right now. The list below is current.", systemImage: "gauge.with.dots.needle.bottom.0percent")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if !refused {
                Section {
                    Picker("Status", selection: $status) {
                        ForEach(AdvisorFilter.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Category", selection: $category) {
                        Text("All categories").tag("")
                        ForEach(advisorCategories, id: \.self) { Text($0.workspaceLabel).tag($0) }
                    }
                    Picker("Shown on", selection: $surface) {
                        Text("Every page").tag("")
                        ForEach(AdvisorSurfaceFilter.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    Picker("Severity", selection: $severity) {
                        Text("Any severity").tag(AdvisorSeverity?.none)
                        ForEach(AdvisorSeverity.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                }
            }
            if let findings {
                Section {
                    WorkspaceRows(findings, empty: emptyText) { finding in
                        NavigationLink {
                            AdvisorFindingView(finding: finding) { revision += 1 }
                        } label: {
                            AdvisorFindingRow(finding: finding)
                        }
                    }
                } header: {
                    Text("\(status.title) · \(findings.count)")
                } footer: {
                    if (loaded?.rows.count ?? 0) >= advisorListCap {
                        Text("Showing the first \(advisorListCap), most urgent first. Narrow the filters to see the rest.")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if findings == nil && issue == nil && !refused { ProgressView() } }
        .navigationTitle("Advisor")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("More", systemImage: "ellipsis.circle") {
                    Button("Check again now", systemImage: "arrow.clockwise") {
                        let asked = owner
                        action.run {
                            let fresh: WorkspaceValue = try await env.api.post("advisor/refresh")
                            if let asked, asked == env.session.workspaceOwner { summary = (asked, fresh.record) }
                            revision += 1
                        }
                    }
                    .disabled(refused)
                    Button("Advisor settings", systemImage: "gearshape") { showingSettings = true }
                }
            }
        }
        .sheet(isPresented: $showingSettings) {
            NavigationStack { AdvisorSettingsView { revision += 1 } }
        }
        .task(id: Key(query: query, revision: revision)) { await load() }
        .refreshable { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
        .workspaceAction(action)
    }

    private var emptyText: String {
        if severity != nil || !category.isEmpty || !surface.isEmpty { return "No \(status.title.lowercased()) recommendations match these filters." }
        return status == .open ? "Nothing needs attention right now." : "No \(status.title.lowercased()) recommendations."
    }

    private func load() async {
        let asked = query
        generation += 1
        let expected = generation
        guard let owner = asked.owner else { return }
        var params: [String: String?] = ["status": asked.status.rawValue, "limit": String(advisorListCap)]
        if !asked.category.isEmpty { params["category"] = asked.category }
        if !asked.surface.isEmpty { params["surface"] = asked.surface }
        let api = env.api
        async let listRead: WorkspaceValue = api.get("advisor/recommendations", query: params)
        async let summaryRead: WorkspaceValue? = try? api.get("advisor/summary")
        async let settingsRead: WorkspaceValue? = try? api.get("advisor/settings")
        do {
            let rows = try await listRead
            let totals = await summaryRead
            let current = await settingsRead
            try Task.checkCancellation()
            guard expected == generation, asked == query else { return }
            loaded = (asked, AdvisorRanking.sorted(rows.record.rows("data")))
            if let totals { summary = (owner, totals.record) } else if summary?.owner != owner { summary = nil }
            summaryProblem = totals == nil
            if let current { settings = (owner, current.record) }
            refused = false
            issue = nil
        } catch is CancellationError {
        } catch {
            guard expected == generation, asked == query else { return }
            if case let APIError.server(code, _) = error, code == 403 || code == 404 {
                refused = true
                loaded = nil
                summary = nil
                settings = nil
                issue = nil
            } else {
                issue = error.localizedDescription
            }
        }
    }
}

private struct AdvisorSummarySection: View {
    let summary: WorkspaceDocument
    let pick: (String) -> Void

    /// A count or score the answer carried; an absent one is unknown, never 100 or zero.
    private func supplied(_ key: String) -> Int? { Int(summary.text(key)) }

    private var headline: String {
        guard let total = supplied("total") else { return "Open recommendations" }
        return total == 0 ? "All clear" : "\(total) open recommendation\(total == 1 ? "" : "s")"
    }

    var body: some View {
        Section {
            HStack(spacing: 16) {
                if let score = supplied("score") {
                    Gauge(value: Double(min(max(score, 0), 100)), in: 0 ... 100) {
                        Text("Score")
                    } currentValueLabel: {
                        Text("\(score)").monospacedDigit()
                    }
                    .gaugeStyle(.accessoryCircularCapacity)
                    .tint(score >= 80 ? WTheme.positive : score >= 50 ? WTheme.warning : WTheme.negative)
                    .accessibilityLabel("Workspace health score")
                    .accessibilityValue("\(score) out of 100")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(headline)
                        .font(.headline)
                    HStack(spacing: 10) {
                        ForEach(AdvisorSeverity.allCases, id: \.self) { severity in
                            let count = summary.int(severity.rawValue)
                            if count > 0 {
                                Label("\(count)", systemImage: severity.symbol)
                                    .foregroundStyle(severity.color)
                                    .accessibilityLabel("\(count) \(severity.rawValue)")
                            }
                        }
                    }
                    .font(.caption.monospacedDigit())
                    if let last = ClientReportDates.parse(summary.text("last_run_at")) {
                        Text("Checked \(last.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Not checked yet").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)
            let surfaces = summary.rows("surfaces").filter { $0.int("total") > 0 }
            ForEach(Array(surfaces.enumerated()), id: \.offset) { _, surface in
                Button {
                    pick(surface.text("surface"))
                } label: {
                    LabeledContent(AdvisorSurfaceFilter.title(surface.text("surface"))) {
                        Text("\(surface.int("total"))").monospacedDigit()
                            .foregroundStyle(surface.int("critical") > 0 ? WTheme.negative : surface.int("high") > 0 ? Color.orange : WTheme.inkSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows only these recommendations")
            }
        } footer: {
            Text(supplied("score") == nil || supplied("total") == nil
                ? "Part of the workspace summary wasn't in the answer, so only what was read is shown."
                : "Counts are open recommendations across the whole workspace.")
        }
    }
}

struct AdvisorFindingRow: View {
    let finding: WorkspaceDocument
    var showsRecord = true

    var body: some View {
        let severity = AdvisorSeverity.of(finding.text("severity"))
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: severity.symbol).foregroundStyle(severity.color).frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(finding.text("title")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                let context = [showsRecord ? finding.text("entity_label") : "", severity.title, finding.text("category").workspaceLabel].filter { !$0.isEmpty }
                Text(context.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(severity.rawValue) severity, \(finding.text("title"))")
    }
}

// MARK: - Finding

struct AdvisorFindingView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var finding: WorkspaceDocument
    @State private var action = WorkspaceAction()
    @State private var confirmApply = false
    @State private var confirmAgent = false
    @State private var dismissing = false
    @State private var dismissReason = ""
    @State private var feedback: Bool?
    @State private var agent = AgentState.idle
    @State private var confirmMute = false
    /// Where the finding was opened; another member or workspace sees none of it.
    @State private var openedFor: WorkspaceOwner?
    /// Whether to offer the finding's campaign or mailbox; off when opened from that record.
    let opensRecord: Bool
    let changed: () -> Void

    /// A metered agent run happens at most once per card: after it ran, or might have, a fresh list read is needed.
    private enum AgentState: Equatable {
        case idle
        case finished(applied: Bool, summary: String, steps: [String])
        case uncertain
    }

    init(finding: WorkspaceDocument, opensRecord: Bool = true, changed: @escaping () -> Void) {
        _finding = State(initialValue: finding)
        self.opensRecord = opensRecord
        self.changed = changed
    }

    private var id: String { finding.recordID }
    private var status: String { finding.text("status") }
    private var here: Bool { openedFor == nil || openedFor == env.session.workspaceOwner }

    var body: some View {
        Group {
            if !here || !env.session.canReadAdvisor {
                ContentUnavailableView("Recommendation unavailable", systemImage: "lock",
                                       description: Text("It belongs to another workspace, or your access no longer includes the Advisor."))
            } else {
                content
            }
        }
        .navigationTitle(here ? finding.text("title", "Recommendation") : "Recommendation")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if openedFor == nil { openedFor = env.session.workspaceOwner } }
        .onChange(of: env.session.workspaceOwner) {
            if openedFor != env.session.workspaceOwner { finding = ["id": .string(id)] }
        }
    }

    private var content: some View {
        let severity = AdvisorSeverity.of(finding.text("severity"))
        let fix = finding.object("action")
        return List {
            Section {
                Label(severity.title + " · " + finding.text("category").workspaceLabel, systemImage: severity.symbol)
                    .foregroundStyle(severity.color)
                if !finding.text("entity_label").isEmpty {
                    LabeledContent(entityTitle, value: finding.text("entity_label"))
                }
                if opensRecord { AdvisorRecordLink(finding: finding) }
                if !finding.text("detail").isEmpty { Text(finding.text("detail")) }
                if status != "open" { LabeledContent("Status", value: status.workspaceLabel) }
                if let until = ClientReportDates.parse(finding.text("snoozed_until")), status == "snoozed" {
                    LabeledContent("Snoozed until", value: until.formatted(date: .abbreviated, time: .omitted))
                }
                if status == "applied" {
                    if let at = ClientReportDates.parse(finding.text("applied_at")) {
                        LabeledContent("Applied", value: at.formatted(date: .abbreviated, time: .shortened))
                    }
                    if !finding.text("applied_by").isEmpty {
                        LabeledContent("By", value: finding.text("applied_by") == env.session.user?.id ? "You" : "A teammate or autopilot")
                    }
                }
                if !finding.text("applied_result").isEmpty { Text(finding.text("applied_result")).font(.callout).foregroundStyle(.secondary) }
            }
            evidenceSection
            if !finding.text("remedy").isEmpty || !finding.strings("steps").isEmpty {
                Section("How to fix it") {
                    if !finding.text("remedy").isEmpty { Text(finding.text("remedy")) }
                    ForEach(Array(finding.strings("steps").enumerated()), id: \.offset) { index, step in
                        Label(step, systemImage: "\(index + 1).circle")
                    }
                }
            }
            let snippets = finding.rows("snippets")
            if !snippets.isEmpty {
                Section("Copy and paste") {
                    ForEach(Array(snippets.enumerated()), id: \.offset) { _, snippet in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(snippet.text("label")).font(.subheadline.weight(.medium))
                            Text(snippet.text("value")).font(.callout.monospaced()).textSelection(.enabled)
                            if !snippet.text("note").isEmpty { Text(snippet.text("note")).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            if !fix.isEmpty, status == "open" { applySection(fix) }
            undoSection(fix)
            agentSection(fix)
            if status == "open" {
                Section("Not now") {
                    Menu {
                        ForEach([1, 7, 30, 90], id: \.self) { days in
                            Button("\(days) day\(days == 1 ? "" : "s")") { snooze(days) }
                        }
                    } label: {
                        Label("Snooze", systemImage: "moon.zzz")
                    }
                    Button("Dismiss", systemImage: "eye.slash", role: .destructive) { dismissing = true }
                }
            }
            if env.session.canAct(.manageSettings), !finding.text("detector_key").isEmpty {
                Section {
                    Button("Stop this check for the workspace", systemImage: "bell.slash") { confirmMute = true }
                        .confirmationDialog("Stop this check for everyone?", isPresented: $confirmMute, titleVisibility: .visible) {
                            Button("Stop this check", role: .destructive) { muteCheck() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Recommendations of this kind stop for every member. You can turn it back on in Advisor settings.")
                        }
                } footer: {
                    Text("For advice that doesn't fit how this workspace sends.")
                }
            }
            Section("Was this helpful?") {
                HStack {
                    Button("Helpful", systemImage: feedback == true ? "hand.thumbsup.fill" : "hand.thumbsup") { send(true) }
                    Spacer()
                    Button("Not helpful", systemImage: feedback == false ? "hand.thumbsdown.fill" : "hand.thumbsdown") { send(false) }
                }
                .buttonStyle(.borderless)
                .disabled(feedback != nil)
                if feedback != nil { Text("Thanks for the feedback.").font(.caption).foregroundStyle(.secondary) }
            }
            Section {
                if let first = ClientReportDates.parse(finding.text("first_seen_at")) {
                    LabeledContent("First seen", value: first.formatted(date: .abbreviated, time: .shortened))
                }
                if let last = ClientReportDates.parse(finding.text("last_seen_at")) {
                    LabeledContent("Last seen", value: last.formatted(date: .abbreviated, time: .shortened))
                }
            }
        }
        .listStyle(.insetGrouped)
        .alert("Dismiss recommendation", isPresented: $dismissing) {
            TextField("Reason (optional)", text: $dismissReason)
            Button("Dismiss", role: .destructive) {
                let reason = String(dismissReason.trimmedField.prefix(500))
                action.run({
                    try await env.api.change(.post, "advisor/recommendations/\(id)/dismiss", ["reason": .string(reason)])
                    finding["status"] = .string("dismissed")
                    changed()
                }, in: openedFor?.orgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It stays hidden unless the problem changes.")
        }
        .workspaceAction(action)
    }

    private var entityTitle: String {
        switch finding.text("entity_type") {
        case "": "Applies to"
        case "email_account": "Mailbox"
        default: finding.text("entity_type").workspaceLabel
        }
    }

    @ViewBuilder private var evidenceSection: some View {
        let evidence = finding.object("evidence")
        let keys = evidence.keys.sorted().filter { !evidence.text($0).isEmpty }
        if !keys.isEmpty {
            Section {
                ForEach(keys, id: \.self) { key in
                    LabeledContent(key.workspaceLabel) { Text(evidence.text(key)).monospacedDigit() }
                }
            } header: {
                Text("What the check saw")
            } footer: {
                Text("Checks run on this workspace's own data against fixed thresholds.")
            }
        }
    }

    // MARK: One-tap fix

    @ViewBuilder private func applySection(_ fix: WorkspaceDocument) -> some View {
        let tool = fix.text("tool")
        let preview = fix.rows("preview")
        Section {
            ForEach(Array(preview.enumerated()), id: \.offset) { _, change in
                LabeledContent(change.text("field").workspaceLabel, value: "\(change.text("from")) → \(change.text("to"))")
            }
            if !AdvisorFixTools.supported(tool) {
                Text("This fix can't be applied from the app. Follow the steps above instead.").font(.callout).foregroundStyle(.secondary)
            } else if !AdvisorFixTools.allowed(tool, env.session) {
                Label("Your role can see this advice but can't make the change.", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
            } else {
                Button(fix.text("label", "Apply fix"), systemImage: "wand.and.stars") { confirmApply = true }
                    .confirmationDialog("Apply this change?", isPresented: $confirmApply, titleVisibility: .visible) {
                        Button(fix.text("label", "Apply fix")) { apply() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(applyMessage(fix))
                    }
            }
        } header: {
            Text("One-tap fix")
        } footer: {
            Text(env.session.aiMetered == false ? "A settings change made as you and recorded in the audit log. It doesn't use AI." : "A settings change made as you and recorded in the audit log. It uses no AI credits.")
        }
    }

    private func applyMessage(_ fix: WorkspaceDocument) -> String {
        let changes = fix.rows("preview").map { "\($0.text("field").workspaceLabel): \($0.text("from")) to \($0.text("to"))" }
        var text = changes.isEmpty ? "The change is made as you." : changes.joined(separator: "\n")
        let undo = fix.object("undo")
        text += undo.isEmpty || !AdvisorFixTools.supported(undo.text("tool"))
            ? "\n\nThe Advisor can't undo this; change it back by hand if needed."
            : "\n\nUndo puts back the value the check recorded, which replaces any change made after the fix."
        return text
    }

    @ViewBuilder private func undoSection(_ fix: WorkspaceDocument) -> some View {
        let undo = fix.object("undo")
        if status == "applied", !undo.isEmpty, AdvisorFixTools.supported(undo.text("tool")) {
            Section {
                if AdvisorFixTools.allowed(undo.text("tool"), env.session) {
                    WorkspaceButton("Undo fix", symbol: "arrow.uturn.backward",
                                    confirmation: "Put back the value the check recorded before the fix? A change made since then is replaced too.") {
                        let updated = try await env.api.change(.post, "advisor/recommendations/\(id)/undo")
                        if updated.record.recordID == id { finding = updated.record } else { finding["status"] = .string("open") }
                        changed()
                    }
                } else {
                    Label("Your role can't undo this change.", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func apply() {
        let expected = id
        action.run({
            let updated = try await env.api.change(.post, "advisor/recommendations/\(expected)/apply")
            guard expected == id else { return }
            if updated.record.recordID == expected { finding = updated.record } else { finding["status"] = .string("applied") }
            changed()
        }, in: openedFor?.orgID)
    }

    // MARK: Agent fix

    /// `CanAgentFix`: only a finding without a one-tap fix, for a member who may use AI, in an unrestricted workspace view.
    private func agentOffered(_ fix: WorkspaceDocument) -> Bool {
        finding.flag("agent_fixable") && fix.isEmpty && status == "open" && env.session.canAct(.useAI) && !env.session.restricted
    }

    @ViewBuilder private func agentSection(_ fix: WorkspaceDocument) -> some View {
        if agentOffered(fix) || agent != .idle {
            Section {
                switch agent {
                case .idle:
                    Button("Fix with Remie", systemImage: "sparkles") { confirmAgent = true }
                        .confirmationDialog("Let Remie fix this?", isPresented: $confirmAgent, titleVisibility: .visible) {
                            Button("Fix with Remie") { runAgent() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Remie works on this as you, within your permissions, and can change campaigns, steps or contacts. " + WorkspaceAICost.confirm(env.session.aiMetered, "each step it takes uses the workspace's AI balance, including steps that end without a change.") + " It can take up to a minute and a half.")
                        }
                case let .finished(applied, summary, steps):
                    Label(applied ? "Remie made a change" : "Remie made no change",
                          systemImage: applied ? "checkmark.circle.fill" : "xmark.circle")
                        .foregroundStyle(applied ? WTheme.positive : WTheme.inkSecondary)
                    if !summary.isEmpty { Text(summary) }
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        Text("• " + step.workspaceLabel).font(.callout).foregroundStyle(.secondary)
                    }
                case .uncertain:
                    Label("Remie may still have finished this.", systemImage: "clock.arrow.circlepath").foregroundStyle(WTheme.warning)
                    Text(env.session.aiMetered == false ? "Go back and refresh the Advisor to see whether it was fixed before trying again, so the work isn't run twice." : "Go back and refresh the Advisor to see whether it was fixed before trying again, so the work isn't run and charged twice.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } header: {
                Text("Fix with Remie")
            } footer: {
                Text("Remie reports the tools it actually called. A run that only read data isn't counted as a fix.")
            }
        }
    }

    private func runAgent() {
        guard agent == .idle else { return }
        let expected = id
        action.run({
            do {
                let result = try await env.api.change(.post, "advisor/recommendations/\(expected)/agent-fix", timeout: 120)
                let record = result.record
                agent = .finished(applied: record.flag("applied"), summary: record.text("summary"), steps: record.strings("steps"))
                if record.flag("applied"), expected == id {
                    finding["status"] = .string("applied")
                    finding["applied_result"] = .string(record.text("summary"))
                    finding["applied_by"] = env.session.user.map { WorkspaceValue.string($0.id) } ?? .null
                    finding["applied_at"] = .string(Date.now.ISO8601Format())
                }
                changed()
            } catch {
                // A refusal before the run leaves it safe to try again; anything else may have run and been charged.
                if case let APIError.server(code, _) = error, (400 ..< 500).contains(code), code != 408 {
                    throw error
                }
                if error is CancellationError || error is RequestScopeError { throw error }
                agent = .uncertain
                changed()
                throw error
            }
        }, in: openedFor?.orgID)
    }

    // MARK: Other actions

    private func snooze(_ days: Int) {
        action.run({
            try await env.api.change(.post, "advisor/recommendations/\(id)/snooze", ["days": .integer(days)])
            finding["status"] = .string("snoozed")
            finding["snoozed_until"] = .string(Date.now.addingTimeInterval(Double(days) * 86400).ISO8601Format())
            changed()
        }, in: openedFor?.orgID)
    }

    /// The settings endpoint replaces the whole object, so the current one is read and sent back with the check added.
    private func muteCheck() {
        let detector = finding.text("detector_key")
        action.run({
            let current: WorkspaceValue = try await env.api.get("advisor/settings")
            var settings = current.record
            var muted = settings.strings("muted_detectors")
            if !muted.contains(detector) { muted.append(detector) }
            settings["muted_detectors"] = .strings(muted)
            try await env.api.change(.patch, "advisor/settings", settings)
            changed()
        }, in: openedFor?.orgID)
    }

    private func send(_ helpful: Bool) {
        action.run({
            try await env.api.change(.post, "advisor/recommendations/\(id)/feedback", ["helpful": .bool(helpful), "reason": .string("")])
            feedback = helpful
        }, in: openedFor?.orgID, announce: false)
    }
}

// MARK: - Settings

struct AdvisorSettingsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var settings: (owner: WorkspaceOwner, doc: WorkspaceDocument)?
    @State private var issue: String?
    let saved: () -> Void

    var body: some View {
        Group {
            if let settings, settings.owner == env.session.workspaceOwner {
                AdvisorSettingsEditor(original: settings.doc, editable: env.session.canAct(.manageSettings) && !env.session.restricted, saved: saved)
            } else if let issue {
                ContentUnavailableView {
                    Label("Couldn't load settings", systemImage: "exclamationmark.triangle")
                } description: { Text(issue) } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Advisor settings")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: env.session.workspaceOwner) { await load() }
    }

    private func load() async {
        issue = nil
        guard let owner = env.session.workspaceOwner else { return }
        do {
            let value: WorkspaceValue = try await env.api.get("advisor/settings")
            guard owner == env.session.workspaceOwner else { return }
            settings = (owner, value.record)
        } catch is CancellationError {
        } catch {
            guard owner == env.session.workspaceOwner else { return }
            settings = nil
            issue = error.localizedDescription
        }
    }
}

private struct AdvisorSettingsEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let original: WorkspaceDocument
    let editable: Bool
    let saved: () -> Void
    @State private var draft: WorkspaceDocument

    init(original: WorkspaceDocument, editable: Bool, saved: @escaping () -> Void) {
        self.original = original
        self.editable = editable
        self.saved = saved
        _draft = State(initialValue: original)
    }

    private var turningOnAutopilot: Bool { draft.flag("autopilot") && !original.flag("autopilot") }

    var body: some View {
        if editable {
            WorkspaceEditor("Advisor settings", valid: draft != original,
                            confirmation: turningOnAutopilot
                                ? "Turn on autopilot? Safe, undoable settings fixes are then applied on their own, as you, until someone turns it off or you leave the workspace."
                                : nil) {
                // The server binds the whole settings object, so the loaded one travels back with the edits.
                try await env.api.change(.patch, "advisor/settings", draft)
                saved()
            } content: { fields }
        } else {
            Form {
                Section { Label("Only members who manage settings can change these.", systemImage: "lock").foregroundStyle(.secondary) }
                fields.disabled(true)
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    /// Categories the server muted that this build doesn't list yet stay visible, so they can be turned back on.
    private var categories: [String] {
        advisorCategories + draft.strings("muted_categories").filter { !advisorCategories.contains($0) }
    }

    private func categoryNote(_ key: String) -> String {
        switch key {
        case "deliverability": "Complaints, bounces, spam placement and domain authentication"
        case "mailbox": "Daily caps, send pacing and mailbox health"
        case "warmup": "Warmup coverage, volume and pool standing"
        case "campaign": "Sequence shape, reply rate, capacity and scheduling"
        case "copy": "Merge variables, length, subject lines and bulk-mail phrasing"
        case "list": "Shared inboxes, consumer domains and suppressed contacts"
        default: "Added after this version of the app"
        }
    }

    @ViewBuilder private var fields: some View {
        Section {
            Toggle("Show recommendations", isOn: $draft.flag("enabled", default: true))
        } footer: {
            Text("Off hides every recommendation and clears the badges. Nothing is deleted; turning it back on restores the current findings.")
        }
        if draft.flag("enabled", true) {
            Section {
                Toggle("Autopilot", isOn: $draft.flag("autopilot"))
            } footer: {
                Text("Applies only safe, undoable fixes on its own, such as lowering a cap above the safe band or widening a send gap. It never pauses sending or edits copy. Fixes run as the member who switched it on, appear in the audit log, and stop if they leave the workspace.")
            }
            Section {
                Picker("Minimum severity", selection: $draft.string("min_severity", default: "low")) {
                    ForEach(AdvisorSeverity.allCases.reversed(), id: \.self) { Text($0.title).tag($0.rawValue) }
                }
            } footer: {
                Text("Anything less urgent is hidden for the whole workspace.")
            }
            Section {
                ForEach(categories, id: \.self) { category in
                    Toggle(isOn: Binding(
                        get: { !draft.strings("muted_categories").contains(category) },
                        set: { on in
                            var muted = draft.strings("muted_categories").filter { $0 != category }
                            if !on { muted.append(category) }
                            draft["muted_categories"] = .strings(muted)
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(category.workspaceLabel)
                            Text(categoryNote(category)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Categories")
            } footer: {
                Text("New categories are on until someone turns them off here.")
            }
            let detectors = draft.strings("muted_detectors")
            Section {
                if detectors.isEmpty {
                    Text("No individual checks are stopped. Stop one from any recommendation.").foregroundStyle(.secondary)
                }
                ForEach(detectors, id: \.self) { detector in
                    HStack {
                        Text(detector.workspaceLabel)
                        Spacer()
                        Button("Turn on") {
                            draft["muted_detectors"] = .strings(detectors.filter { $0 != detector })
                        }
                        .buttonStyle(.borderless)
                    }
                }
            } header: {
                Text("Stopped checks")
            }
        }
    }
}

import SwiftUI

/// Google Sheets sources and runs; opened from a campaign, it lists only that campaign's sources and new ones enroll into it.
struct LeadSourcesView: View {
    @Environment(AppEnvironment.self) private var env
    var campaign: SheetSyncCampaign?

    var body: some View {
        if SheetSyncAccess(session: env.session).read {
            SheetSourcesList(campaign: campaign)
        } else {
            ContentUnavailableView("Needs Manage contacts", systemImage: "lock",
                                   description: Text("Google Sheets sources create and update contacts, so they need a role that can manage contacts across the whole workspace."))
                .navigationTitle("Google Sheets")
        }
    }
}

// MARK: - Source fields

enum SheetSourceFields {
    /// What a source is configured to do; status and results are left out, so a run never reads as an edit.
    static let config = ["connection_id", "sheet_id", "sheet_title", "tab_title", "has_header", "column_mapping", "dedup",
                         "target_campaign_id", "category_ids", "segment_ids", "subscribed_default", "label"]
    static let editable = ["sheet_id", "sheet_title", "tab_title", "has_header", "column_mapping", "dedup",
                           "category_ids", "segment_ids", "subscribed_default", "label"]

    /// Null, empty lists and blank strings read alike, as the server drops them.
    static func normalized(_ value: WorkspaceValue?) -> WorkspaceValue? {
        switch value {
        case .none, .some(.null): nil
        case let .some(.array(items)) where items.isEmpty: nil
        case let .some(.string(text)) where text.trimmedField.isEmpty: nil
        case let .some(other): other
        }
    }

    static func fingerprint(_ source: WorkspaceDocument) -> WorkspaceDocument {
        var out: WorkspaceDocument = [:]
        for key in config { if let value = normalized(source[key]) { out[key] = value } }
        return out
    }

    /// Only what differs from `base`; a value the member emptied is sent as empty, and a removed campaign as `clear_campaign`.
    static func changes(from base: WorkspaceDocument, to data: WorkspaceDocument) -> WorkspaceDocument {
        var out: WorkspaceDocument = [:]
        for key in editable where normalized(base[key]) != normalized(data[key]) {
            out[key] = normalized(data[key]) ?? (["category_ids", "segment_ids"].contains(key) ? .array([]) : .string(""))
        }
        let before = base.text("target_campaign_id"), after = data.text("target_campaign_id")
        if before != after {
            if after.isEmpty { out["clear_campaign"] = .bool(true) } else { out["target_campaign_id"] = .string(after) }
        }
        return out
    }

    static func sheetID(from input: String) -> String {
        let raw = input.trimmedField
        if let url = URL(string: raw), url.host()?.lowercased() == "docs.google.com",
           let d = url.pathComponents.firstIndex(of: "d"), url.pathComponents.indices.contains(d + 1) {
            return url.pathComponents[d + 1]
        }
        return raw
    }
}

// MARK: - Runs

/// This screen's sync runs, by source: the reviewed request each one sends again after a lost answer, and how it ended.
@MainActor @Observable
final class SheetSyncRuns {
    private(set) var results: [String: WorkspaceDocument] = [:]
    private(set) var failures: [String: SheetRetry] = [:]
    private(set) var running: Set<String> = []
    /// Kept per member, workspace and source, so switching away and back still sees an uncertain run.
    private var pending: [String: SheetPendingWrite] = [:]
    @ObservationIgnored private var owner: WorkspaceOwner?

    private func slot(_ id: String, _ owner: WorkspaceOwner?) -> String? {
        owner.map { "\($0.userID)|\($0.orgID)|\(id)" }
    }

    /// A new member or workspace starts with no results from the last one; kept requests stay with theirs.
    func bind(_ owner: WorkspaceOwner?) {
        guard owner != self.owner else { return }
        self.owner = owner
        results = [:]
        failures = [:]
        running = []
        for (key, write) in pending where write.intent.owner == owner {
            if let state = write.state { failures[String(key.split(separator: "|").last ?? "")] = state }
        }
    }

    func write(_ id: String) -> SheetPendingWrite? { slot(id, owner).flatMap { pending[$0] } }

    /// Only after the member confirmed starting anew over an earlier attempt that may have run.
    func discard(_ id: String) {
        guard let key = slot(id, owner) else { return }
        pending[key] = nil
        failures[id] = nil
    }

    func hasPending(_ id: String, reviewed: WorkspaceDocument) -> Bool {
        guard let kept = write(id) else { return false }
        return kept.mayHaveRun && kept.fingerprint == SheetSourceFields.fingerprint(reviewed) && kept.resendable
    }

    /// The source create the editor sent, kept here so a new editor still sees an uncertain save.
    func createWrite() -> SheetPendingWrite? { write("\u{1F}create") }

    func keepCreate(_ write: SheetPendingWrite?, for owner: WorkspaceOwner) {
        guard let key = slot("\u{1F}create", owner) else { return }
        pending[key] = write
    }

    /// Runs the source as `reviewed` (the server checks the settings still match); a retry within the key's lifetime gets the first result.
    func run(_ id: String, reviewed: WorkspaceDocument, session: SessionStore) async throws {
        guard !running.contains(id), let owner = session.workspaceOwner, owner == self.owner, let key = slot(id, owner) else { return }
        let fingerprint = SheetSourceFields.fingerprint(reviewed)
        running.insert(id)
        defer { running.remove(id) }
        var write: SheetPendingWrite
        if let kept = pending[key], kept.fingerprint == fingerprint, kept.resendable {
            write = kept
        } else {
            if let kept = pending[key], kept.mayHaveRun {
                // A changed review or a lapsed or unknown attempt: check first, then start anew deliberately.
                var stopped = kept
                if !kept.intent.live { stopped.state = SheetRetry.lapsed }
                pending[key] = stopped
                failures[id] = stopped.state
                return
            }
            pending[key] = nil
            failures[id] = nil
            let current: WorkspaceValue = try await session.api.get("lead-sync/sources/\(id)")
            guard SheetSourceFields.fingerprint(current.record) == fingerprint else {
                throw WorkspaceIssue("This source's settings changed since you reviewed them, so nothing ran. Review them again.")
            }
            write = SheetPendingWrite(fingerprint: fingerprint,
                                      intent: try await SheetSendIntent.make("lead-sync/sources/\(id)/sync", fields: nil, session: session, timeout: 300))
            pending[key] = write
        }
        do {
            let answer = try await write.attempt(session)
            pending[key] = nil
            guard self.owner == owner else { return }
            failures[id] = nil
            let result = answer.record.object("result")
            results[id] = result.isEmpty ? ["total": .integer(0)] : result
        } catch {
            // A definite refusal frees the key; a held request with a lapsed key ran nowhere and is dropped too.
            if case .refused? = write.state { pending[key] = nil } else if !write.mayHaveRun, !write.intent.live { pending[key] = nil } else { pending[key] = write }
            if self.owner == owner { failures[id] = write.state }
            if let failure = error as? APIError, failure.code == "reauth_required" { throw failure }
            if error is CancellationError { throw CancellationError() }
        }
    }
}

// MARK: - List

private struct SheetSourcesList: View {
    @Environment(AppEnvironment.self) private var env
    let campaign: SheetSyncCampaign?
    @State private var runs = SheetSyncRuns()
    @State private var connection: SheetConnection?
    @State private var connectionRead = false
    @State private var connectionIssue: String?
    @State private var signIn = WorkspaceAction()

    private var access: SheetSyncAccess { SheetSyncAccess(session: env.session) }

    private var query: WorkspaceQuery {
        WorkspaceQuery("lead-sync/sources", query: campaign.map { ["campaign_id": $0.id] } ?? [:])
    }

    var body: some View {
        WorkspaceScreen(campaign == nil ? "Google Sheets" : "Sheets for this campaign", query) {
            accountSection
        } content: { page, load in
            Section {
                WorkspaceRows(page.rows, empty: campaign == nil ? "No linked sheets yet." : "No sheets feed this campaign yet.") { source in
                    NavigationLink {
                        SheetSourceDetail(id: source.recordID, campaign: campaign, runs: runs, connection: connection, listChanged: load.reload)
                    } label: {
                        sourceRow(source)
                    }
                }
            } header: {
                Text("Sources")
            } footer: {
                if !access.write {
                    Text("Your access here is read-only, so sources can't be added, edited or synced.")
                }
            }
        }
        .workspaceAction(signIn)
        .task(id: env.session.workspaceOwner) { await readConnection() }
        .onChange(of: env.session.workspaceOwner, initial: true) { runs.bind(env.session.workspaceOwner) }
    }

    private func sourceRow(_ source: WorkspaceDocument) -> some View {
        let id = source.recordID
        let failed = source.text("status") == "error" || runs.failures[id] != nil
        var detail = [source.text("tab_title")].filter { !$0.isEmpty }
        if runs.running.contains(id) {
            detail.append("Syncing…")
        } else if !source.text("last_synced_at").isEmpty {
            detail.append("Synced \(IntegrationText.date(source.text("last_synced_at")))")
        } else {
            detail.append("Never synced")
        }
        return WorkspaceRow(source.firstText(["label", "sheet_title", "sheet_id"]), detail.joined(separator: " · "),
                            symbol: failed ? "exclamationmark.triangle" : "tablecells",
                            color: failed ? WTheme.warning : WTheme.accentDeep)
    }

    @ViewBuilder private var accountSection: some View {
        Section {
            if let campaign {
                LabeledContent("Campaign", value: campaign.name)
            }
            if !connectionRead {
                if let connectionIssue {
                    Label(connectionIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again", systemImage: "arrow.clockwise") { Task { await readConnection() } }
                } else {
                    HStack { Text("Checking the Google account…").foregroundStyle(.secondary); Spacer(); ProgressView() }
                }
            } else if let connection {
                WorkspaceRow(connection.account, connection.needsReconnect ? "Needs reconnecting" : "Sheets are read with this Google account",
                             symbol: connection.needsReconnect ? "exclamationmark.arrow.circlepath" : "checkmark.circle.fill",
                             color: connection.needsReconnect ? WTheme.warning : WTheme.positive)
                if connection.needsReconnect {
                    if access.authorize {
                        Button("Reconnect Google", systemImage: "arrow.clockwise") { authorize(reconnect: connection) }
                    } else {
                        Text("Google stopped accepting this sign-in, so sheets can't be read. Ask a member with Manage settings to reconnect it.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    if access.write {
                        NavigationLink {
                            SheetSourceEditor(mode: .create(connection), campaign: campaign, runs: runs)
                        } label: {
                            Label("Add a sheet", systemImage: "plus")
                        }
                    }
                    if access.authorize {
                        Button("Reconnect Google", systemImage: "arrow.clockwise") { authorize(reconnect: connection) }
                            .font(.subheadline)
                    }
                }
            } else if access.authorize {
                Text("Connect the Google account that can open your sheets. Google asks you to approve read access in its own sign-in screen; Warmbly reads only the sheets you add here.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Connect Google Sheets", systemImage: "link") { authorize(reconnect: nil) }
            } else if access.write {
                Text("No Google account is connected for sheets yet. A member with Manage contacts and Manage settings connects it once, then you can add sheets here.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("No Google account is connected for sheets.").foregroundStyle(.secondary)
            }
        } header: {
            Text("Google account")
        }
    }

    private func readConnection() async {
        let owner = env.session.workspaceOwner
        connectionIssue = nil
        connectionRead = false
        do {
            let current = try await SheetGoogleSignIn.current(env.api)
            guard owner == env.session.workspaceOwner else { return }
            connection = current
            connectionRead = true
        } catch is CancellationError {
            return
        } catch {
            guard owner == env.session.workspaceOwner else { return }
            connection = nil
            connectionIssue = (error as? APIError).map { failure -> String in
                if case .server(404, _) = failure { return "This server doesn't offer Google Sheets sources. Ask whoever runs it to update Warmbly." }
                return failure.localizedDescription
            } ?? error.localizedDescription
        }
    }

    private func authorize(reconnect: SheetConnection?) {
        let owner = env.session.workspaceOwner
        signIn.run({
            let (bound, note) = try await SheetGoogleSignIn.authorize(env.api, reconnect: reconnect)
            guard owner == env.session.workspaceOwner else { return }
            connection = bound
            connectionRead = true
            connectionIssue = nil
            signIn.notice = note ?? "Sheets are now read with \(bound.account)."
        }, in: owner?.orgID)
    }
}

// MARK: - Detail

private struct SheetSourceDetail: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let id: String
    let campaign: SheetSyncCampaign?
    let runs: SheetSyncRuns
    let connection: SheetConnection?
    let listChanged: () -> Void

    private var access: SheetSyncAccess { SheetSyncAccess(session: env.session) }

    var body: some View {
        WorkspaceScreen("Sheet source", .init("lead-sync/sources/\(id)")) { page, load in
            let source = page.root
            Section {
                WorkspaceRow(source.firstText(["label", "sheet_title", "sheet_id"]), source.text("sheet_title"), symbol: "tablecells")
                LabeledContent("Tab", value: source.text("tab_title", "First tab"))
                if !source.text("a1_range").isEmpty {
                    LabeledContent("Range read") { Text(source.text("a1_range")).font(.footnote.monospaced()).textSelection(.enabled) }
                }
                LabeledContent("Header row", value: source.flag("has_header") ? "First row has column names" : "No header row")
                LabeledContent("Duplicates", value: SheetSyncText.dedup(source.text("dedup")))
                LabeledContent("New contacts", value: source.flag("subscribed_default", true) ? "Subscribed" : "Unsubscribed")
                LabeledContent("Campaign") { SheetCampaignName(id: source.text("target_campaign_id"), fixed: campaign) }
                if !source.strings("category_ids").isEmpty { LabeledContent("Labels", value: "\(source.strings("category_ids").count)") }
                if !source.strings("segment_ids").isEmpty { LabeledContent("Segments", value: "\(source.strings("segment_ids").count)") }
                if let connection, !source.text("connection_id").isEmpty, source.text("connection_id") != connection.id {
                    Label("This source reads through an earlier Google sign-in, not \(connection.account). If its syncs fail, remove it and add the sheet again.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            }
            Section("Last sync") {
                LabeledContent("Status", value: source.text("status", "idle") == "error" ? "Failed" : (source.text("last_synced_at").isEmpty ? "Never synced" : "Finished"))
                if !source.text("last_synced_at").isEmpty {
                    LabeledContent("Synced", value: IntegrationText.date(source.text("last_synced_at")))
                }
                if !source.text("last_error").isEmpty {
                    Text(source.text("last_error")).font(.footnote).foregroundStyle(WTheme.negative).textSelection(.enabled)
                }
            }
            if let result = runs.results[id] {
                SheetSyncResultView(result: result)
            } else if !source.object("last_result").isEmpty {
                SheetSyncResultView(result: source.object("last_result"))
            }
            if access.write {
                Section {
                    NavigationLink {
                        SheetRunReview(source: source, campaign: campaign, runs: runs, finished: load.reload)
                    } label: {
                        Label(runs.running.contains(id) ? "Syncing…" : "Review and sync now", systemImage: "arrow.triangle.2.circlepath")
                    }
                    NavigationLink {
                        SheetSourceEditor(mode: .edit(source), campaign: campaign, runs: runs) { _ in
                            load.reload()
                            listChanged()
                        }
                    } label: {
                        Label("Edit settings", systemImage: "slider.horizontal.3")
                    }
                }
                Section {
                    WorkspaceButton("Remove source", symbol: "trash", destructive: true,
                                    confirmation: "Stop using this sheet as a contact source? Contacts it already brought in stay, and so do their campaigns.") {
                        try await env.api.change(.delete, "lead-sync/sources/\(id)")
                        listChanged()
                        dismiss()
                    }
                }
            }
        }
    }
}

/// A campaign's name, read only where the member may see campaigns.
private struct SheetCampaignName: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    var fixed: SheetSyncCampaign?
    @State private var name: String?

    var body: some View {
        Text(id.isEmpty ? "None" : (fixed?.id == id ? fixed?.name : name) ?? "A campaign")
            .foregroundStyle(.secondary)
            .task(id: id) {
                guard !id.isEmpty, fixed?.id != id, SheetSyncAccess(session: env.session).chooseCampaign else { return }
                let owner = env.session.workspaceOwner
                guard let row: WorkspaceValue = try? await env.api.get("campaigns/\(id)"), owner == env.session.workspaceOwner else { return }
                let read = row.record.object("campaign").isEmpty ? row.record : row.record.object("campaign")
                name = read.text("name", "A campaign")
            }
    }
}

// MARK: - Run review

/// Everything one sync will do, read fresh, then the run itself. The run sends exactly what was reviewed.
private struct SheetRunReview: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let source: WorkspaceDocument
    let campaign: SheetSyncCampaign?
    let runs: SheetSyncRuns
    let finished: () -> Void
    @State private var action = WorkspaceAction()
    @State private var asked: WorkspaceAsk<WorkspaceDocument>?
    /// A new run over an earlier one that may have run; asked separately from the usual confirmation.
    @State private var freshAsked: WorkspaceAsk<WorkspaceDocument>?
    @State private var campaignName: String?

    private var id: String { source.recordID }

    var body: some View {
        let failure = runs.failures[id]
        let kept = runs.write(id)
        Form {
            Section {
                Text(SheetSyncText.runSummary(source, campaign: source.text("target_campaign_id").isEmpty ? nil : (campaignLabel)))
                if source.text("dedup") == "create_duplicate" {
                    Label("Running this again adds the same people again.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                }
                Text("Only import people you have a lawful basis to email, such as their consent or an existing business relationship.")
                    .font(.footnote).foregroundStyle(.secondary)
            } header: {
                Text("What this sync does")
            }
            Section("Source") {
                LabeledContent("Sheet", value: source.firstText(["sheet_title", "sheet_id"]))
                LabeledContent("Tab", value: source.text("tab_title", "First tab"))
                LabeledContent("Mapped columns", value: "\(source.rows("column_mapping").filter { $0.text("target") != "ignore" }.count)")
                LabeledContent("Campaign") { SheetCampaignName(id: source.text("target_campaign_id"), fixed: campaign) }
            }
            if let failure {
                Section {
                    Label(failure.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    if let kept, kept.fingerprint == SheetSourceFields.fingerprint(source), kept.resendable, kept.state != nil {
                        Button(Self.retryLabel(kept.state), systemImage: "arrow.clockwise") { send(source) }
                    }
                    if kept?.needsFreshStart == true || (kept?.mayHaveRun == true && kept?.fingerprint != SheetSourceFields.fingerprint(source)) {
                        Button("Check the source's last sync", systemImage: "arrow.uturn.backward") {
                            finished()
                            dismiss()
                        }
                    }
                }
            }
            if let result = runs.results[id] {
                SheetSyncResultView(result: result)
            }
            Section {
                Button {
                    let message = SheetSyncText.runSummary(source, campaign: source.text("target_campaign_id").isEmpty ? nil : campaignLabel)
                    if let kept, kept.mayHaveRun, !(kept.resendable && kept.fingerprint == SheetSourceFields.fingerprint(source)) {
                        freshAsked = WorkspaceAsk(source, message: "An earlier sync of this source may already have run, and Warmbly can't ask how it ended. Start a new one only if its last result shows it didn't. " + message,
                                                  session: env.session)
                    } else {
                        asked = WorkspaceAsk(source, message: message, session: env.session)
                    }
                } label: {
                    if runs.running.contains(id) {
                        HStack { ProgressView(); Text("Syncing… larger sheets can take a few minutes") }
                    } else {
                        Text(runs.results[id] == nil ? "Sync now" : "Sync again").frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(runs.running.contains(id) || !SheetSyncAccess(session: env.session).write)
            } footer: {
                if runs.hasPending(id, reviewed: source) {
                    Text("An earlier run of this review didn't confirm. Syncing again unchanged sends that same request, so Warmbly returns its result instead of starting another. After 20 hours it can no longer ask, and you'll be asked to check first.")
                }
            }
        }
        .navigationTitle("Review sync")
        .navigationBarTitleDisplayMode(.inline)
        .workspaceAction(action)
        .confirmationDialog(asked?.message ?? "", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                            titleVisibility: .visible, presenting: asked) { ask in
            Button("Sync now") {
                asked = nil
                guard ask.current(env.session) else { action.error = WorkspaceAsk<Void>.outdated; return }
                send(ask.value)
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Start a new sync?", isPresented: Binding(get: { freshAsked != nil }, set: { if !$0 { freshAsked = nil } }),
                            titleVisibility: .visible, presenting: freshAsked) { ask in
            Button("Start a new sync", role: .destructive) {
                freshAsked = nil
                guard ask.current(env.session) else { action.error = WorkspaceAsk<Void>.outdated; return }
                runs.discard(id)
                send(ask.value)
            }
            Button("Cancel", role: .cancel) {}
        } message: { ask in
            Text(ask.message)
        }
        .onChange(of: env.session.workspaceOwner) { asked = nil; freshAsked = nil }
        .task(id: source.text("target_campaign_id")) { await readCampaignName() }
    }

    private static func retryLabel(_ state: SheetRetry?) -> String {
        if case .processing? = state { return "Check again" }
        return "Try again"
    }

    private var campaignLabel: String {
        if let campaign, campaign.id == source.text("target_campaign_id") { return campaign.name }
        return campaignName ?? "its campaign"
    }

    private func readCampaignName() async {
        let target = source.text("target_campaign_id")
        guard !target.isEmpty, campaign?.id != target, SheetSyncAccess(session: env.session).chooseCampaign else { return }
        guard let row: WorkspaceValue = try? await env.api.get("campaigns/\(target)") else { return }
        let read = row.record.object("campaign").isEmpty ? row.record : row.record.object("campaign")
        campaignName = read.text("name").isEmpty ? nil : read.text("name")
    }

    private func send(_ reviewed: WorkspaceDocument) {
        action.run({
            try await runs.run(id, reviewed: reviewed, session: env.session)
            if runs.results[id] != nil { finished() }
        }, in: env.session.currentOrgID)
    }
}

// MARK: - Editor

private struct SheetSourceEditor: View {
    enum Mode {
        case create(SheetConnection)
        case edit(WorkspaceDocument)
    }

    /// What the review sheet showed, fixed when it opened.
    private struct Review: Identifiable {
        let id = UUID()
        let fields: WorkspaceDocument
        let fingerprint: WorkspaceDocument
        let summary: String
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let mode: Mode
    let campaign: SheetSyncCampaign?
    let runs: SheetSyncRuns
    var saved: (WorkspaceDocument) -> Void = { _ in }

    @State private var data: WorkspaceDocument
    private let baseline: WorkspaceDocument
    @State private var lookup: String
    @State private var tabs: [String] = []
    @State private var preview: WorkspaceDocument?
    /// The sheet and tab the open preview and the mapping were made for; an answer for another is dropped.
    @State private var previewFor: String?
    @State private var mappingFor: String?
    @State private var action = WorkspaceAction()
    @State private var review: Review?
    /// How the last save attempt ended; the request itself is kept on `runs`, so a new editor still sees it.
    @State private var createFailure: SheetRetry?
    @State private var created: WorkspaceDocument?
    @State private var staleCreate: Review?

    init(mode: Mode, campaign: SheetSyncCampaign?, runs: SheetSyncRuns, saved: @escaping (WorkspaceDocument) -> Void = { _ in }) {
        self.mode = mode
        self.campaign = campaign
        self.runs = runs
        self.saved = saved
        switch mode {
        case let .create(connection):
            var initial: WorkspaceDocument = [
                "connection_id": .string(connection.id), "dedup": .string("update"), "has_header": .bool(true),
                "subscribed_default": .bool(true), "category_ids": .array([]), "segment_ids": .array([]),
            ]
            if let campaign { initial["target_campaign_id"] = .string(campaign.id) }
            baseline = [:]
            _data = State(initialValue: initial)
            _lookup = State(initialValue: "")
            _mappingFor = State(initialValue: nil)
        case let .edit(source):
            let config = source.only(SheetSourceFields.config)
            baseline = config
            _data = State(initialValue: config)
            _lookup = State(initialValue: source.text("sheet_id"))
            _mappingFor = State(initialValue: Self.place(source.text("sheet_id"), source.text("tab_title")))
        }
    }

    private static func place(_ sheet: String, _ tab: String) -> String { sheet + "\u{1F}" + tab }

    private var creating: Bool { if case .create = mode { return true }; return false }
    private var connectionID: String { data.text("connection_id") }
    private var parsedSheet: String { SheetSourceFields.sheetID(from: lookup) }
    private var currentPlace: String { Self.place(data.text("sheet_id"), data.text("tab_title")) }
    private var previewCurrent: Bool { preview != nil && previewFor == currentPlace }
    private var access: SheetSyncAccess { SheetSyncAccess(session: env.session) }

    /// Why the source can't be saved yet, in the order to fix them.
    private var problems: [String] {
        var out: [String] = []
        if data.text("sheet_id").isEmpty || data.text("sheet_id") != parsedSheet {
            out.append(parsedSheet.isEmpty ? "Paste the sheet's link or ID." : "Load the tabs of this sheet.")
            return out
        }
        if data.text("tab_title").isEmpty && !tabs.isEmpty { out.append("Choose a tab.") }
        if mappingFor != currentPlace { out.append("Load the columns of this tab and check where each one goes.") }
        let mapping = data.rows("column_mapping")
        if !mapping.contains(where: { $0.text("target") == "email" }) { out.append("Map one column to Email.") }
        if mapping.contains(where: { $0.text("target") == "custom" && $0.text("custom_key").trimmedField.isEmpty }) {
            out.append("Give every custom field column a field key.")
        }
        if !creating && SheetSourceFields.changes(from: baseline, to: data).isEmpty { out.append("Nothing has changed yet.") }
        return out
    }

    var body: some View {
        Form {
            accountSection
            sheetSection
            columnsSection
            contactSection
            campaignSection
            if creating, let note = createFailure ?? runs.createWrite()?.state, created == nil {
                Section {
                    Label(note.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                }
            }
            if let created {
                createdSection(created)
            } else {
                Section {
                    Button {
                        openReview()
                    } label: {
                        Text(creating ? "Review and save" : "Review changes").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!problems.isEmpty || action.busy || !access.write)
                } footer: {
                    if !problems.isEmpty { Text(problems.joined(separator: " ")) }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(creating ? "Add a sheet" : "Sheet settings")
        .navigationBarTitleDisplayMode(.inline)
        .workspaceAction(action)
        .interactiveDismissDisabled(action.busy)
        .navigationBarBackButtonHidden(action.busy)
        .sheet(item: $review) { item in reviewSheet(item) }
        .confirmationDialog("An earlier save may have arrived", isPresented: Binding(get: { staleCreate != nil }, set: { if !$0 { staleCreate = nil } }),
                            titleVisibility: .visible, presenting: staleCreate) { item in
            Button("Save as a new source anyway", role: .destructive) {
                if let owner = env.session.workspaceOwner { runs.keepCreate(nil, for: owner) }
                createFailure = nil
                staleCreate = nil
                review = item
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("An earlier save of a sheet didn't confirm, and Warmbly can't resend it as it was. Check the sources list first so the same sheet isn't added twice.")
        }
        .onChange(of: env.session.workspaceOwner) { review = nil; staleCreate = nil; createFailure = nil }
        .onAppear { WorkspaceActivity.shared.editorOpened() }
        .onDisappear { WorkspaceActivity.shared.editorClosed() }
    }

    // MARK: Sections

    @ViewBuilder private var accountSection: some View {
        if case let .create(connection) = mode {
            Section {
                LabeledContent("Google account", value: connection.account)
            } footer: {
                Text("The sheet must be one this Google account can open.")
            }
        }
    }

    private var sheetSection: some View {
        Section {
            TextField("Source name (optional)", text: $data.string("label"))
            TextField("Sheet link or ID", text: $lookup, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("Load tabs", systemImage: "arrow.down.doc") { loadTabs() }
                .disabled(parsedSheet.isEmpty || connectionID.isEmpty)
            if !data.text("sheet_title").isEmpty, data.text("sheet_id") == parsedSheet {
                LabeledContent("Spreadsheet", value: data.text("sheet_title"))
            }
            if !tabs.isEmpty, data.text("sheet_id") == parsedSheet {
                Picker("Tab", selection: Binding(get: { data.text("tab_title") }, set: { data["tab_title"] = .string($0) })) {
                    ForEach(tabs, id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.navigationLink)
            } else if !data.text("tab_title").isEmpty {
                LabeledContent("Tab", value: data.text("tab_title"))
            }
        } header: {
            Text("Spreadsheet")
        } footer: {
            if !creating && tabs.isEmpty { Text("Load tabs to choose a different tab or sheet.") }
        }
    }

    @ViewBuilder private var columnsSection: some View {
        if let preview, previewCurrent {
            Section {
                LabeledContent("Rows found", value: "\(preview.int("total_rows"))")
                let inferred = preview["inferred_columns"]?.items.map(\.text) ?? []
                if !inferred.isEmpty {
                    Text("Warmbly guessed where \(inferred.count == 1 ? "one column goes" : "\(inferred.count) columns go") from their contents. Check them below.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("Preview")
            }
            ContactColumnMapping(data: $data, preview: preview, key: "column_mapping")
        } else if data.text("sheet_id") == parsedSheet, !data.text("sheet_id").isEmpty {
            Section {
                let mapped = data.rows("column_mapping").filter { $0.text("target") != "ignore" }
                if mappingFor == currentPlace && !mapped.isEmpty {
                    ForEach(Array(mapped.enumerated()), id: \.offset) { _, item in
                        LabeledContent("Column \(item.int("index") + 1)",
                                       value: item.text("target") == "custom" ? "Custom: \(item.text("custom_key"))" : item.text("target").workspaceLabel)
                    }
                }
                Button(mappingFor == currentPlace ? "Load columns to edit the mapping" : "Load columns", systemImage: "tablecells") { loadPreview() }
                    .disabled(connectionID.isEmpty)
            } header: {
                Text("Columns")
            }
        }
    }

    private var contactSection: some View {
        Section {
            Picker("Duplicates", selection: $data.string("dedup", default: "update")) {
                ForEach(SheetSyncText.dedupOptions, id: \.1) { Text($0.0).tag($0.1) }
            }
            Toggle("Subscribe new contacts", isOn: $data.flag("subscribed_default", default: true))
            WorkspaceFields(data: $data, fields: [
                .init("category_ids", "Labels", .many(.labels)),
                .init("segment_ids", "Segments", .many(.segments)),
            ])
        } header: {
            Text("Contacts")
        } footer: {
            Text(data.text("dedup") == "create_duplicate"
                ? "Every sync adds every row as a new contact, even when the email exists. Syncing twice adds everyone twice."
                : "A column mapped to Subscribed overrides the default for its row.")
        }
    }

    @ViewBuilder private var campaignSection: some View {
        Section {
            if let campaign {
                LabeledContent("Campaign", value: campaign.name)
            } else if access.chooseCampaign {
                WorkspaceSelection(title: "Campaign", source: .campaigns, selected: $data.singleID("target_campaign_id"))
                if !data.text("target_campaign_id").isEmpty {
                    Button("Don't enroll in a campaign", role: .destructive) { data["target_campaign_id"] = .null }
                }
            } else {
                LabeledContent("Campaign") { SheetCampaignName(id: data.text("target_campaign_id")) }
            }
        } header: {
            Text("Campaign")
        } footer: {
            if campaign != nil {
                Text("Set because you started from this campaign. Every synced contact joins it, and it emails them on its schedule while it runs.")
            } else if !access.chooseCampaign && !data.text("target_campaign_id").isEmpty {
                Text("You can't see campaigns, so this stays as it is.")
            } else {
                Text("Optional. Synced contacts join the campaign, which emails them on its schedule while it runs.")
            }
        }
    }

    private func createdSection(_ source: WorkspaceDocument) -> some View {
        let id = source.recordID
        return Group {
            Section {
                Label("Saved \(source.firstText(["label", "sheet_title"]))", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(WTheme.positive)
                if runs.running.contains(id) {
                    HStack { ProgressView(); Text("Running its first sync…") }
                }
                if let failure = runs.failures[id] {
                    Label("The source is saved, but its first sync didn't finish. \(failure.message)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                    if let kept = runs.write(id), kept.resendable, kept.state != nil {
                        Button("Try the sync again", systemImage: "arrow.clockwise") { firstSync(source) }
                    } else if runs.write(id)?.mayHaveRun == true {
                        Text("Check this source's last result in the sources list before syncing it again.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Button("Done") { dismiss() }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .disabled(runs.running.contains(id))
            }
            if let result = runs.results[id] { SheetSyncResultView(result: result) }
        }
    }

    // MARK: Review

    private func openReview() {
        guard problems.isEmpty else { return }
        let fields: WorkspaceDocument
        if creating {
            var out = data.only(SheetSourceFields.config)
            if (out.text("label")).trimmedField.isEmpty { out["label"] = data["sheet_title"] }
            if out["target_campaign_id"] == .null { out["target_campaign_id"] = nil }
            fields = out
        } else {
            fields = SheetSourceFields.changes(from: baseline, to: data)
        }
        let item = Review(fields: fields, fingerprint: SheetSourceFields.fingerprint(data), summary: summary(fields))
        // An earlier save that may have arrived is resent only as it was, inside its key's lifetime.
        if creating, let kept = runs.createWrite(), kept.mayHaveRun, kept.fingerprint != item.fingerprint || !kept.resendable {
            staleCreate = item
            return
        }
        review = item
    }

    private func summary(_ fields: WorkspaceDocument) -> String {
        if creating {
            let mapped = data.rows("column_mapping").filter { $0.text("target") != "ignore" }.count
            var text = "Adds \(data.text("sheet_title", "this sheet")), tab \(data.text("tab_title", "the first tab")), with \(mapped) mapped column\(mapped == 1 ? "" : "s"). "
            text += SheetSyncText.dedup(data.text("dedup")) + ". "
            text += data.flag("subscribed_default", true) ? "New contacts are subscribed. " : "New contacts are unsubscribed. "
            if !data.text("target_campaign_id").isEmpty {
                text += "Synced contacts join \(campaign?.name ?? "the chosen campaign"), which emails them on its schedule while it runs."
            }
            return text
        }
        let names = fields.keys.sorted().map { key -> String in
            switch key {
            case "clear_campaign": "campaign removed"
            case "target_campaign_id": "campaign"
            case "column_mapping": "column mapping"
            case "category_ids": "labels"
            case "segment_ids": "segments"
            case "subscribed_default": "subscribe default"
            case "dedup": "duplicate handling"
            default: key.workspaceLabel.lowercased()
            }
        }
        return "Changes: \(names.joined(separator: ", ")). Other settings stay as they are, and nothing is imported until the next sync."
    }

    private func reviewSheet(_ item: Review) -> some View {
        NavigationStack {
            Form {
                Section("What happens") { Text(item.summary) }
                if creating {
                    Section {
                        Text("Only import people you have a lawful basis to email, such as their consent or an existing business relationship.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Section {
                        Button("Save") { commit(item, thenSync: false) }
                            .frame(maxWidth: .infinity, minHeight: 44)
                        Button("Save and sync now") { commit(item, thenSync: true) }
                            .frame(maxWidth: .infinity, minHeight: 44)
                    } footer: {
                        Text("Sync now reads every row of the tab and \(data.text("dedup") == "create_duplicate" ? "adds each as a new contact" : "creates or updates contacts").")
                    }
                } else {
                    Section {
                        Button("Save changes") { commit(item, thenSync: false) }
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
            }
            .navigationTitle(creating ? "Review new source" : "Review changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { review = nil } } }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: Requests

    private func loadTabs() {
        let sheet = parsedSheet
        let connection = connectionID
        let owner = env.session.workspaceOwner
        action.run({
            let meta = try await env.api.change(.post, "lead-sync/google/spreadsheet",
                                                ["connection_id": .string(connection), "sheet_id": .string(sheet)], timeout: 60).record
            // A newer sheet, account or workspace was chosen while this was read.
            guard owner == env.session.workspaceOwner, sheet == parsedSheet, connection == connectionID else { return }
            let names = meta.rows("tabs").sorted { $0.int("index") < $1.int("index") }.map { $0.text("title") }
            tabs = names
            data["sheet_id"] = .string(meta.text("sheet_id", sheet))
            lookup = meta.text("sheet_id", sheet)
            data["sheet_title"] = meta["title"] ?? .string("")
            if !names.contains(data.text("tab_title")) { data["tab_title"] = names.first.map(WorkspaceValue.string) ?? .string("") }
            if names.isEmpty { throw WorkspaceIssue("That spreadsheet has no tabs to read.") }
        }, in: owner?.orgID, announce: false)
    }

    private func loadPreview() {
        let place = currentPlace
        let sheet = data.text("sheet_id"), tab = data.text("tab_title"), connection = connectionID
        let owner = env.session.workspaceOwner
        action.run({
            let answer = try await env.api.change(.post, "lead-sync/google/preview", [
                "connection_id": .string(connection), "sheet_id": .string(sheet), "tab_title": .string(tab),
            ], timeout: 90).record
            guard owner == env.session.workspaceOwner, place == currentPlace, connection == connectionID else { return }
            preview = answer
            previewFor = place
            // A mapping made for this sheet and tab stays; one made for another is replaced by the suggestion.
            if mappingFor != place || data.rows("column_mapping").isEmpty {
                data["column_mapping"] = answer["suggested_mapping"] ?? .array([])
                data["has_header"] = .bool(answer.flag("has_header", true))
                mappingFor = place
            }
        }, in: owner?.orgID, announce: false)
    }

    private func commit(_ item: Review, thenSync: Bool) {
        review = nil
        // The settings moved after the review opened.
        guard SheetSourceFields.fingerprint(data) == item.fingerprint, problems.isEmpty else {
            action.error = "The settings changed after you reviewed them, so nothing was saved. Review them again."
            return
        }
        if creating { create(item, thenSync: thenSync) } else { update(item) }
    }

    private func create(_ item: Review, thenSync: Bool) {
        guard created == nil, let owner = env.session.workspaceOwner else { return }
        let session = env.session
        action.run({
            // Read on every run, a retry after a fresh sign-in included, so it never takes a second key silently.
            var write: SheetPendingWrite
            if let kept = runs.createWrite(), kept.fingerprint == item.fingerprint, kept.resendable {
                write = kept
            } else if let kept = runs.createWrite(), kept.mayHaveRun {
                staleCreate = item
                createFailure = kept.intent.live ? kept.state : SheetRetry.lapsed
                return
            } else {
                // Sources read through the workspace's current Google account; one replaced since it was shown is not used.
                guard let now = try await SheetGoogleSignIn.current(session.api), now.id == item.fields.text("connection_id") else {
                    throw WorkspaceIssue("The workspace's Google account for sheets changed since you started. Go back and add the sheet again.")
                }
                write = SheetPendingWrite(fingerprint: item.fingerprint,
                                          intent: try await SheetSendIntent.make("lead-sync/sources", fields: item.fields, session: session, timeout: 60))
                runs.keepCreate(write, for: owner)
            }
            createFailure = nil
            let source: WorkspaceDocument
            do {
                source = try await write.attempt(session).record
            } catch {
                if case .refused? = write.state {
                    runs.keepCreate(nil, for: owner)
                } else if !write.mayHaveRun, !write.intent.live {
                    runs.keepCreate(nil, for: owner)
                } else {
                    runs.keepCreate(write, for: owner)
                }
                createFailure = write.state
                if let failure = error as? APIError, failure.code == "reauth_required" { throw failure }
                if error is CancellationError { throw CancellationError() }
                return
            }
            guard !source.recordID.isEmpty else {
                // A success this build can't read may still have saved the source.
                write.state = .unknown("Warmbly answered but didn't return the source, so it may have been saved. Check the sources list before adding it again.")
                runs.keepCreate(write, for: owner)
                createFailure = write.state
                return
            }
            runs.keepCreate(nil, for: owner)
            created = source
            saved(source)
            // Inside the same run, so the sync starts while this action still owns the screen.
            if thenSync { try await runs.run(source.recordID, reviewed: source, session: session) }
        }, in: owner.orgID)
    }

    private func firstSync(_ source: WorkspaceDocument) {
        let session = env.session
        action.run({
            try await runs.run(source.recordID, reviewed: source, session: session)
        }, in: session.workspaceOwner?.orgID)
    }

    private func update(_ item: Review) {
        guard case let .edit(original) = mode else { return }
        let path = "lead-sync/sources/\(original.recordID)"
        let owner = env.session.workspaceOwner
        action.run({
            // Someone else's save since this opened is never overwritten.
            let fresh: WorkspaceValue = try await env.api.get(path)
            guard SheetSourceFields.fingerprint(fresh.record) == SheetSourceFields.fingerprint(baseline) else {
                throw WorkspaceIssue("Someone changed this source since you opened it, so your changes weren't saved. Go back and open it again to see theirs.")
            }
            let updated = try await env.api.change(.patch, path, item.fields, timeout: 60).record
            guard owner == env.session.workspaceOwner else { return }
            saved(updated)
            dismiss()
        }, in: owner?.orgID)
    }
}

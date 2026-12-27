import Combine
import SwiftUI

/// Agency client workspaces and their sends; caps only limit the agency's existing allowance and move no money.
struct AgencyClientsView: View {
    @Environment(AppEnvironment.self) private var env
    let store: AgencyStore
    @State private var meter = AgencyClientMeter()
    @State private var adding = false
    @State private var opening: WorkspaceDocument?
    @State private var viewing: WorkspaceDocument?
    @State private var search = ""

    private var rows: [WorkspaceDocument] {
        search.isEmpty ? store.clients : store.clients.filter { $0.text("name").localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        List {
            if store.agency.isEmpty, store.loaded {
                Section {
                    Label(store.issue ?? "This agency couldn\u{2019}t be read for your account.", systemImage: "lock")
                        .foregroundStyle(WTheme.negative)
                }
            } else if store.clients.isEmpty {
                Section {
                    Text("Each client gets its own workspace: its own mailboxes, contacts, campaigns and inbox.")
                        .foregroundStyle(.secondary)
                    if store.canManage {
                        Button("Add client", systemImage: "plus") { adding = true }.frame(minHeight: 44)
                    }
                }
            } else {
                if let issue = meter.issue {
                    Section {
                        Label("This period\u{2019}s sends couldn\u{2019}t be loaded. \(issue)", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(WTheme.warning)
                        Button("Try again") { Task { await meter.load(env.api, env.session, store: store) } }
                    }
                }
                Section {
                    ForEach(rows, id: \.agencyOrgID) { client in
                        NavigationLink {
                            AgencyClientDetailView(store: store, clientID: client.agencyOrgID, meter: meter)
                        } label: {
                            WorkspaceRow(client.text("name", "Client"), capLine(client),
                                         symbol: store.access(client.agencyOrgID) == "none" ? "lock" : "building.2",
                                         value: meter.used[client.agencyOrgID].map(AgencyFormat.sends) ?? "")
                        }
                        .swipeActions(edge: .leading) {
                            Button("Open", systemImage: "arrow.up.forward.app") { opening = client }.tint(WTheme.accentDeep)
                            if store.access(client.agencyOrgID) != "none" {
                                Button("View as client", systemImage: "eye") { viewing = client }.tint(.indigo)
                            }
                        }
                    }
                } footer: {
                    Text("The number is campaign sends this period, drawn from the agency's shared pool.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $search, prompt: "Find a client")
        .navigationTitle("Clients")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.canManage {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add client", systemImage: "plus") { adding = true }
                }
            }
        }
        .sheet(isPresented: $adding) {
            NavigationStack { AgencyAddClientSheet(store: store) }
        }
        .onChange(of: store.canManage) { if !store.canManage { adding = false } }
        .agencyOpensClient($opening, store: store)
        .agencyViewsAsClient($viewing, agencyID: store.agencyID, access: { store.access($0) })
        .task(id: store.scope) { await meter.load(env.api, env.session, store: store) }
        .refreshable {
            await store.load(env.api, env.session)
            await meter.load(env.api, env.session, store: store)
        }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in
            Task { await meter.load(env.api, env.session, store: store) }
        }
    }

    private func capLine(_ client: WorkspaceDocument) -> String {
        var parts: [String] = []
        if client.agencyHas("monthly_send_limit") {
            parts.append("Cap \(AgencyFormat.sends(client.int64("monthly_send_limit"))) / month")
        }
        if meter.aiMetered != false, let ai = client.double("monthly_ai_limit_usd") { parts.append("AI \(AgencyFormat.usd(ai)) / month") }
        return parts.isEmpty ? "No monthly cap" : parts.joined(separator: " · ")
    }
}

/// This period's sends by client and whether AI is metered, read for one store scope.
@MainActor @Observable
final class AgencyClientMeter {
    private(set) var used: [String: Int64] = [:]
    /// nil until the AI balance is read: unknown is neither metered nor free.
    private(set) var aiMetered: Bool?
    private(set) var issue: String?
    private var scope: AgencyStore.Scope?
    private var generation = 0

    func load(_ api: APIClient, _ session: SessionStore, store: AgencyStore) async {
        let scope = store.scope
        guard let context = scope.context, context.shown(session), !store.agency.isEmpty else {
            reset()
            return
        }
        if self.scope != scope { reset() }
        self.scope = scope
        generation += 1
        let request = generation
        let base = store.base
        var usage: WorkspaceValue?
        var ai: WorkspaceValue?
        var failure: Error?
        do {
            let value: WorkspaceValue = try await context.bound(session) { try await api.get(base + "/usage") }
            usage = value
        } catch {
            failure = error
        }
        // AI metering is read on its own: an instance without AI answers this one alone with an error.
        do {
            let value: WorkspaceValue = try await context.bound(session) { try await api.get(base + "/ai-balance") }
            ai = value
        } catch {
            ai = nil
        }
        guard !Task.isCancelled, request == generation, store.scope == scope, context.shown(session) else { return }
        if let usage {
            used = Dictionary(usage.record.rows("clients").map { ($0.agencyOrgID, $0.int64("used")) }) { a, _ in a }
            issue = nil
        } else if let failure {
            if !MigrationStore.transient(failure) { used = [:] }
            issue = failure.localizedDescription
        }
        if let ai {
            aiMetered = !ai.record.flag("unmetered", true)
        } else {
            aiMetered = nil
        }
    }

    func reset() {
        generation += 1
        used = [:]
        aiMetered = nil
        issue = nil
        scope = nil
    }
}

/// One client: open it, set its monthly caps, or take it out of the agency.
private struct AgencyClientDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: AgencyStore
    let clientID: String
    let meter: AgencyClientMeter
    @State private var opening: WorkspaceDocument?
    @State private var viewing: WorkspaceDocument?
    @State private var editingCaps: WorkspaceDocument?
    @State private var asking: WorkspaceAsk<WorkspaceDocument>?
    @State private var action = WorkspaceAction()

    private var client: WorkspaceDocument { store.client(clientID) ?? [:] }

    var body: some View {
        let row = store.overviewRow(clientID)
        List {
            if client.isEmpty {
                ContentUnavailableView("No longer a client", systemImage: "building.2",
                                       description: Text(store.agency.isEmpty
                                                         ? "This agency can\u{2019}t be read for your account now."
                                                         : "This workspace left the agency or was removed from it."))
            } else {
                Section {
                    WorkspaceRow(client.text("name", "Client"), accessLine(row.text("access")), symbol: "building.2")
                    Button("Open workspace", systemImage: "arrow.up.forward.app") { opening = client }
                        .frame(minHeight: 44)
                    if row.text("access") != "none" {
                        Button("View as client", systemImage: "eye") { viewing = client }
                            .frame(minHeight: 44)
                    }
                    if !client.text("added_at").isEmpty {
                        LabeledContent("Client since", value: AgencyFormat.date(client.text("added_at")))
                    }
                }
                Section {
                    LabeledContent("Monthly send cap", value: !client.agencyHas("monthly_send_limit")
                        ? "None" : AgencyFormat.sends(client.int64("monthly_send_limit")))
                    switch meter.aiMetered {
                    case true?:
                        LabeledContent("Monthly AI cap", value: client.double("monthly_ai_limit_usd").map { AgencyFormat.usd($0) } ?? "None")
                    case nil:
                        LabeledContent("Monthly AI cap", value: client.double("monthly_ai_limit_usd").map { AgencyFormat.usd($0) } ?? "Unknown")
                    case false?:
                        EmptyView()
                    }
                    if store.canManage {
                        Button("Change caps", systemImage: "slider.horizontal.3") { editingCaps = client }.frame(minHeight: 44)
                    }
                } header: {
                    Text("Share of the agency")
                } footer: {
                    Text("A cap limits how much of the agency's shared send pool or AI balance this client may use each period. It moves no money, buys nothing and changes no plan.")
                }
                if store.canManage {
                    Section {
                        Button("Remove from agency", systemImage: "link.badge.minus", role: .destructive) {
                            asking = WorkspaceAsk(client, message: "Remove \(client.text("name", "this client")) from \(store.name)?", session: env.session)
                        }
                        .frame(minHeight: 44)
                    } footer: {
                        Text("Needs a recent sign-in.")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(client.text("name", "Client"))
        .navigationBarTitleDisplayMode(.inline)
        .agencyOpensClient($opening, store: store)
        .agencyViewsAsClient($viewing, agencyID: store.agencyID, access: { store.access($0) })
        .sheet(item: Binding(get: { editingCaps.map(CapsEdit.init) }, set: { editingCaps = $0?.client })) { edit in
            NavigationStack { AgencyClientCapsSheet(store: store, client: edit.client, aiMetered: meter.aiMetered) }
        }
        // A role that no longer manages, or a client that left, closes what only a manager could open.
        .onChange(of: store.canManage) { if !store.canManage { editingCaps = nil; asking = nil } }
        .onChange(of: client.isEmpty) { if client.isEmpty { editingCaps = nil; asking = nil } }
        .confirmationDialog(asking?.message ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                            titleVisibility: .visible, presenting: asking) { ask in
            Button("Remove client", role: .destructive) { detach(ask) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The workspace keeps its mailboxes, contacts and campaigns, but it is no longer covered by the agency's plan, so its campaigns can pause until it has a plan of its own. Your staff lose access to it, and any reserved sending capacity the agency gave it is released.")
        }
        .workspaceAction(action)
    }

    private struct CapsEdit: Identifiable {
        let client: WorkspaceDocument
        var id: String { client.agencyOrgID }
    }

    private func accessLine(_ access: String) -> String {
        switch access {
        case "full": "You have full access"
        case "restricted": "You have limited access"
        case "none": "You are not a member of this workspace"
        default: ""
        }
    }

    private func detach(_ ask: WorkspaceAsk<WorkspaceDocument>) {
        asking = nil
        guard ask.current(env.session), store.canManage, store.client(ask.value.agencyOrgID) != nil else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        let path = store.base + "/clients/\(ask.value.agencyOrgID)"
        let scope = store.scope
        action.run({
            guard store.scope == scope else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
            try await env.api.change(.delete, path)
            await env.session.refreshMembership()
            await store.load(env.api, env.session)
            dismiss()
        }, in: ask.org)
    }
}

/// Client send and AI caps: only changed fields are sent; raising or removing a cap is confirmed first.
private struct AgencyClientCapsSheet: View {
    @Environment(AppEnvironment.self) private var env
    let store: AgencyStore
    let client: WorkspaceDocument
    /// nil when AI metering couldn't be read; the AI cap is then shown but not changed.
    let aiMetered: Bool?
    private let opened: AgencyStore.Scope
    private let originalSend: Int?
    private let originalAI: Decimal?
    @State private var sendOn: Bool
    @State private var send: Int?
    @State private var aiOn: Bool
    @State private var ai: Decimal?

    /// `agency.MaxClientMonthlyLimit` and `credits.ReloadMonthlyLimitMax` ($50,000), checked in `CheckClientLimits`.
    static let maxSends = 100_000_000
    static let maxAI: Decimal = 50_000

    init(store: AgencyStore, client: WorkspaceDocument, aiMetered: Bool?) {
        self.store = store
        self.client = client
        self.aiMetered = aiMetered
        opened = store.scope
        let send = client.agencyHas("monthly_send_limit") ? Int(client.int64("monthly_send_limit")) : nil
        let ai = Self.decimal(client, "monthly_ai_limit_usd")
        originalSend = send
        originalAI = ai
        _sendOn = State(initialValue: send != nil)
        _send = State(initialValue: send)
        _aiOn = State(initialValue: ai != nil)
        _ai = State(initialValue: ai)
    }

    private static func decimal(_ doc: WorkspaceDocument, _ key: String) -> Decimal? {
        guard case .number(let n) = doc[key] else { return nil }
        return n
    }

    private var newSend: Int? { sendOn ? send : nil }
    private var newAI: Decimal? { aiOn ? ai.map(Self.cents) : nil }
    private var sendChanged: Bool { newSend != originalSend }
    private var aiChanged: Bool { aiMetered == true && newAI != originalAI.map(Self.cents) }
    private var aiEditable: Bool { aiMetered == true }

    private static func cents(_ value: Decimal) -> Decimal {
        var input = value
        var out = Decimal()
        NSDecimalRound(&out, &input, 2, .plain)
        return out
    }

    private var valid: Bool {
        guard sendChanged || aiChanged, store.canManage else { return false }
        if sendOn { guard let send, send >= 0, send <= Self.maxSends else { return false } }
        if aiOn, aiEditable { guard let ai, ai >= 0, ai <= Self.maxAI else { return false } }
        return true
    }

    private var name: String { client.text("name", "this client") }

    /// Asked when a change lets the client use more, or stops it sending: raising or removing a cap, or a zero send cap.
    private var confirmation: String? {
        var lines: [String] = []
        if sendChanged {
            let more = newSend == nil || (originalSend != nil && (newSend ?? 0) > (originalSend ?? 0))
            if more || newSend == 0 {
                lines.append("Sends: " + (newSend.map { "\(AgencyFormat.sends(Int64($0))) a month" } ?? "no cap") + ", was "
                             + (originalSend.map { AgencyFormat.sends(Int64($0)) } ?? "no cap") + ".")
            }
        }
        if aiChanged {
            let more = newAI == nil || (originalAI != nil && (newAI ?? 0) > (originalAI ?? 0))
            if more {
                lines.append("AI: " + (newAI.map { "\(Self.usd($0)) a month" } ?? "no cap") + ", was "
                             + (originalAI.map(Self.usd) ?? "no cap") + ".")
            }
        }
        guard !lines.isEmpty else { return nil }
        return "Change \(name)'s caps in \(store.name)? " + lines.joined(separator: " ")
            + " The client draws on the agency's existing pool and balance; nothing is bought or charged."
    }

    private static func usd(_ value: Decimal) -> String { value.formatted(.currency(code: "USD")) }

    var body: some View {
        WorkspaceEditor("Monthly caps", valid: valid, confirmation: confirmation) {
            try await save()
        } content: {
            Section {
                Toggle("Limit sends", isOn: $sendOn)
                if sendOn {
                    LabeledContent("Sends per month") {
                        TextField("Sends", value: $send, format: .number.grouping(.never))
                            .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    }
                }
            } header: {
                Text("Campaign sends")
            } footer: {
                Text(sendOn
                     ? "Between 0 and 100,000,000 sends a month. At 0 the client sends no campaign mail."
                     : "No cap: the client may use any of the agency's shared pool.")
            }
            switch aiMetered {
            case true?:
                Section {
                    Toggle("Limit AI", isOn: $aiOn)
                    if aiOn {
                        LabeledContent("AI per month, USD") {
                            TextField("Amount", value: $ai, format: .number.precision(.fractionLength(0...2)))
                                .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                        }
                    }
                } header: {
                    Text("AI")
                } footer: {
                    Text("Between $0 and $50,000 a month from the agency's AI balance. It moves no money.")
                }
            case nil:
                Section {
                    LabeledContent("AI per month", value: originalAI.map(Self.usd) ?? "Unknown")
                } footer: {
                    Text("AI metering couldn\u{2019}t be read, so the AI cap is left as it is.")
                }
            case false?:
                EmptyView()
            }
            if !store.canManage {
                Section {
                    Label("Only the agency's owners and admins change caps.", systemImage: "lock").foregroundStyle(WTheme.negative)
                }
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { AgencyCloseButton() } }
    }

    private func save() async throws {
        // Only for the member, agency and role it was opened under, and only over the caps it opened with.
        guard store.scope == opened, store.canManage, let current = store.client(client.agencyOrgID) else {
            throw WorkspaceIssue("The agency or your role changed since this opened, so nothing was saved.")
        }
        var patch: WorkspaceDocument = [:]
        if sendChanged {
            let now = current.agencyHas("monthly_send_limit") ? Int(current.int64("monthly_send_limit")) : nil
            guard now == originalSend else { throw Self.moved }
            patch["monthly_send_limit"] = newSend.map(WorkspaceValue.integer) ?? .null
        }
        if aiChanged {
            guard Self.decimal(current, "monthly_ai_limit_usd").map(Self.cents) == originalAI.map(Self.cents) else { throw Self.moved }
            patch["monthly_ai_limit_usd"] = newAI.map(WorkspaceValue.number) ?? .null
        }
        guard !patch.isEmpty else { return }
        try await env.api.change(.patch, store.base + "/clients/\(client.agencyOrgID)", patch)
        await store.load(env.api, env.session)
    }

    private static let moved = WorkspaceIssue("Someone changed this client's caps since you opened them. Close and open again to see the current caps.")
}

/// Adds a client workspace (membership only); a lost answer is never resent but re-read for review.
private struct AgencyAddClientSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: AgencyStore
    @State private var mode = 0
    @State private var name = ""
    @State private var timezone = TimeZone.current.identifier
    @State private var attach: String?
    /// The agency scope the sheet opened in; a request goes out only while it is still the one shown.
    @State private var opened: AgencyStore.Scope?
    /// The request the member confirmed, held while a fresh sign-in is asked, so the retry sends exactly it.
    @State private var reviewed: Request?
    /// A request whose answer was lost; while set, nothing is sent from here.
    @State private var unresolved: Unresolved?
    @State private var checking = false
    @State private var askingNew = false

    struct Request: Equatable {
        var attach: String?
        var name: String
        var timezone: String
        var workspaceName: String

        var label: String { attach == nil ? name : workspaceName }
    }

    struct Unresolved: Equatable {
        enum Finding: Equatable { case checking, added, notSeen, unreadable }
        var request: Request
        /// Clients the agency had before the request, so a same-named older client is never taken for the new one.
        var before: Set<String>
        var finding: Finding
    }

    /// Workspaces the caller owns and that belong to no agency; only the owner may attach one.
    private var candidates: [OrganizationMember] {
        let me = env.session.user?.id
        return env.session.memberships.filter { $0.agency == nil && $0.organization?.ownerUserID == me && me != nil }
    }

    private var current: Request {
        if mode == 0 { return Request(attach: nil, name: name.trimmedField, timezone: timezone, workspaceName: "") }
        let workspace = candidates.first { $0.organizationID == attach }?.organization?.name ?? "this workspace"
        return Request(attach: attach ?? "", name: "", timezone: "", workspaceName: workspace)
    }

    private var ready: Bool {
        guard store.canAddClients, unresolved == nil, opened == nil || store.scope == opened else { return false }
        return mode == 0 ? !name.trimmedField.isEmpty && TimeZone(identifier: timezone) != nil
            : attach.map { id in candidates.contains { $0.organizationID == id } } ?? false
    }

    var body: some View {
        WorkspaceEditor(mode == 0 ? "New client" : "Bring a workspace", submit: "Add", valid: ready,
                        confirmation: confirmation) {
            try await send()
        } content: {
            if let unresolved {
                review(unresolved)
            }
            Section {
                Picker("Add", selection: $mode) {
                    Text("New workspace").tag(0)
                    Text("Existing").tag(1)
                }
                .pickerStyle(.segmented)
            }
            .disabled(unresolved != nil)
            if !store.canAddClients {
                Section {
                    Label("Only the agency\u{2019}s owner or an admin can add clients, and the agency needs a plan in force first.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                }
            }
            if mode == 0 {
                Section {
                    TextField("Client name", text: $name).textInputAutocapitalization(.words)
                    Picker("Time zone", selection: $timezone) {
                        ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.navigationLink)
                } footer: {
                    Text("The workspace is owned by the agency's owner and runs on the agency's plan; its sends draw from the shared pool. Every staff member joins it: owners and admins as Admin, members as Manager. Nothing is charged.")
                }
                .disabled(unresolved != nil)
            } else {
                Section {
                    if candidates.isEmpty {
                        Text("You own no workspace that could join. Only a workspace's owner can bring it into an agency, and a workspace already in one cannot join another.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(candidates) { m in
                        Button {
                            attach = m.organizationID
                        } label: {
                            HStack {
                                WorkspaceRow(m.organization?.name ?? "Workspace", m.organizationID == env.session.currentOrgID ? "Open now" : "")
                                if attach == m.organizationID {
                                    Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep)
                                }
                            }
                        }
                        .buttonStyle(.borderless)
                        .accessibilityAddTraits(attach == m.organizationID ? .isSelected : [])
                    }
                } footer: {
                    Text("A workspace that pays for its own plan, or is on its own free trial, cannot join until that ends, so it is never billed twice. Needs a recent sign-in.")
                }
                .disabled(unresolved != nil)
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { AgencyCloseButton() } }
        .onAppear { if opened == nil, store.scope.context != nil { opened = store.scope } }
        .onChange(of: mode) { reviewed = nil }
        .onChange(of: store.scope) { if store.scope != opened { reviewed = nil } }
    }

    private var confirmation: String {
        let request = current
        if request.attach == nil {
            return "Create \(request.name) under \(store.name), in the \(request.timezone) time zone? It runs on the agency's plan and its sends draw from the shared pool. Every agency staff member joins it: owners and admins as Admin, members as Manager. Nothing is charged and no plan changes."
        }
        return "Bring \(request.workspaceName) into \(store.name)? It moves onto the agency's plan and its sends count toward the shared pool; if it pays for its own plan or is on its own trial, it is refused and nothing changes. Every agency staff member joins it, so they can see its mailboxes, contacts and campaigns. Nothing is charged."
    }

    // MARK: - Sending

    /// Checks who, where and what again (also on a fresh-sign-in retry), sends once, and never resends a lost answer.
    private func send() async throws {
        let request = current
        guard unresolved == nil else { throw WorkspaceIssue("Check what happened to the last request before adding another.") }
        if let reviewed, reviewed != request {
            self.reviewed = nil
            throw WorkspaceIssue("The details changed after you confirmed them, so nothing was sent. Review them and add again.")
        }
        reviewed = request
        // The agency and this member's role are read again, so a lost role or plan is refused before anything leaves.
        await store.load(env.api, env.session)
        guard let context = store.scope.context, context.shown(env.session), store.scope == opened, store.issue == nil else {
            reviewed = nil
            throw WorkspaceIssue("The agency or your account changed since this opened, so nothing was sent. Close this and open it again.")
        }
        guard store.canAddClients else {
            reviewed = nil
            throw WorkspaceIssue("You can no longer add clients to \(store.name), so nothing was sent.")
        }
        let path: String
        let fields: WorkspaceDocument
        if let id = request.attach {
            guard candidates.contains(where: { $0.organizationID == id }) else {
                reviewed = nil
                throw WorkspaceIssue("You no longer own \(request.workspaceName), or it already belongs to an agency, so nothing was sent.")
            }
            path = store.base + "/clients/attach"
            fields = ["organization_id": .string(id)]
        } else {
            guard !request.name.isEmpty, TimeZone(identifier: request.timezone) != nil else {
                reviewed = nil
                throw WorkspaceIssue("Enter a client name and a time zone.")
            }
            path = store.base + "/clients"
            fields = ["name": .string(request.name), "timezone": .string(request.timezone)]
        }
        let before = Set(store.clients.map(\.agencyOrgID))
        do {
            _ = try await context.bound(env.session) { try await env.api.change(.post, path, fields) }
        } catch let failure as APIError where failure.code == "reauth_required" {
            // Refused before anything ran; the retry sends this same request after the checks above.
            throw failure
        } catch {
            if Self.lost(error) {
                reviewed = nil
                await reconcile(Unresolved(request: request, before: before, finding: .checking))
                if error is CancellationError { throw error }
                throw WorkspaceIssue("No clear answer arrived, so Warmbly checked the agency again instead of sending it twice. See the result above.")
            }
            reviewed = nil
            throw error
        }
        reviewed = nil
        await env.session.refreshMembership()
        await store.load(env.api, env.session)
    }

    /// No answer, an answer that can't be read, a server failure or a key conflict: the change may have happened.
    private static func lost(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        guard let error = error as? APIError else { return false }
        switch error {
        case .network, .decoding: return true
        case let .server(status, payload):
            if status >= 500 || status == 499 || status == 408 { return true }
            return status == 409 && (payload?.code == "idempotency_outcome_unknown" || payload?.code == nil)
        default: return false
        }
    }

    /// Reads the memberships and the agency again and says whether the request's client is there now.
    private func reconcile(_ pending: Unresolved) async {
        var pending = pending
        pending.finding = .checking
        unresolved = pending
        checking = true
        defer { checking = false }
        await env.session.refreshMembership()
        await store.load(env.api, env.session)
        guard unresolved?.request == pending.request else { return }
        // A cancelled read left the last list in place, which proves nothing either way.
        if Task.isCancelled || store.issue != nil || store.agency.isEmpty || store.scope != opened {
            pending.finding = .unreadable
        } else if let id = pending.request.attach {
            pending.finding = store.client(id) != nil ? .added : .notSeen
        } else {
            let match = store.clients.contains {
                !pending.before.contains($0.agencyOrgID)
                    && $0.text("name").compare(pending.request.name, options: [.caseInsensitive]) == .orderedSame
            }
            pending.finding = match ? .added : .notSeen
        }
        unresolved = pending
    }

    @ViewBuilder
    private func review(_ pending: Unresolved) -> some View {
        let label = pending.request.label
        Section {
            switch pending.finding {
            case .checking:
                Label("Checking the agency for \(label)\u{2026}", systemImage: "arrow.triangle.2.circlepath")
            case .added:
                Label("\(label) is now one of \(store.name)\u{2019}s clients. Nothing else was sent.", systemImage: "checkmark.circle")
                    .foregroundStyle(WTheme.positive)
                Button("Done") { dismiss() }.frame(minHeight: 44)
            case .notSeen:
                Label("\(label) isn\u{2019}t among the agency\u{2019}s clients yet. The server may still be finishing the request, so it can appear shortly.",
                      systemImage: "questionmark.circle")
                    .foregroundStyle(WTheme.warning)
            case .unreadable:
                Label("The agency couldn\u{2019}t be read again, so whether \(label) was added is unknown.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.warning)
            }
            if pending.finding != .added {
                Button("Check again") { Task { await reconcile(pending) } }
                    .disabled(checking)
                    .frame(minHeight: 44)
                Button("Start a new request", role: .destructive) { askingNew = true }
                    .disabled(checking)
                    .frame(minHeight: 44)
                    .confirmationDialog("Start a new request?", isPresented: $askingNew, titleVisibility: .visible) {
                        Button("Start a new request", role: .destructive) { unresolved = nil }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(pending.request.attach == nil
                             ? "Only do this if you are sure \(label) wasn\u{2019}t created. Adding it again can create a second workspace with the same name."
                             : "Only do this if you are sure \(label) didn\u{2019}t join. Nothing is sent until you review and add again.")
                    }
            }
        } header: {
            Text("Last request")
        } footer: {
            if pending.finding != .added {
                Text("Warmbly doesn\u{2019}t send a request again on its own. Check the client list, or start a new request only once you know the first one didn\u{2019}t go through.")
            }
        }
    }
}

import Combine
import SwiftUI

/// Migrations for a workspace, or an agency's with `agencyID` (optional `clientAccess`; the server checks each target).
struct MigrationView: View {
    @Environment(AppEnvironment.self) private var env
    let scope: MigrationScope
    let clients: [WorkspaceDocument]
    let clientAccess: [String: String]

    init(agencyID: String? = nil, clients: [WorkspaceDocument] = [], clientAccess: [String: String] = [:]) {
        scope = MigrationScope(agencyID: agencyID)
        self.clients = clients
        self.clientAccess = clientAccess
    }

    var body: some View {
        // Workspace migrations need contact management and full scope (`errRestricted`); the agency route checks its staff.
        if scope.isAgency || (env.session.can(.manageContacts) && !env.session.restricted) {
            MigrationHomeView(scope: scope, givenClients: clients, clientAccess: clientAccess)
                .id(env.session.user?.id)
        } else {
            ContentUnavailableView {
                Label("Not available", systemImage: "lock")
            } description: {
                Text(env.session.restricted
                     ? "A migration writes across the whole workspace, so it needs access to all of it, not only granted mailboxes or campaigns."
                     : "Migrating needs permission to manage contacts. Bringing campaigns needs permission to manage campaigns, and mailboxes permission to manage mailboxes.")
            }
            .navigationTitle("Migrate")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// Providers, clients and migrations for one scope, polled while moving; refusals clear, transient failures mark stale.
@MainActor @Observable
final class MigrationStore {
    let scope: MigrationScope
    private(set) var providers: [WorkspaceDocument] = []
    private(set) var clients: [WorkspaceDocument] = []
    /// Agency only: how far the caller reaches into each client (`overview` access), when the caller knows.
    private(set) var clientAccess: [String: String] = [:]
    private(set) var rows: [WorkspaceDocument] = []
    private(set) var next = ""
    private(set) var loaded = false
    private(set) var loadingMore = false
    private(set) var issue: String?
    /// Who and where the rows on screen were read for.
    private(set) var context: MigrationContext?
    /// Clients handed in by the agency screen, used until the first read of this store's own.
    private var given: [WorkspaceDocument]
    private var givenAccess: [String: String]
    private var generation = 0
    /// Pages on screen, so a refresh brings back as many and no more.
    private var pages = 1
    /// Cursors already followed for the rows on screen.
    private var followed: Set<String> = []

    init(scope: MigrationScope, clients: [WorkspaceDocument], clientAccess: [String: String] = [:]) {
        self.scope = scope
        given = clients
        givenAccess = clientAccess
        self.clients = clients
        self.clientAccess = clientAccess
    }

    var active: Bool { rows.contains { MigrationStatus.active($0.text("status")) } }

    /// Rows from an earlier read that a later one could not replace.
    var isStale: Bool { loaded && issue != nil }

    func provider(_ id: String) -> WorkspaceDocument? { providers.first { $0.text("id") == id } }

    func toolLabel(_ m: WorkspaceDocument) -> String {
        provider(m.text("provider"))?.text("label") ?? m.text("label", m.text("provider").workspaceLabel)
    }

    /// Whether the caller may land a migration in this client: a member with full access (restricted access is refused).
    func canTarget(_ orgID: String) -> Bool {
        guard clients.contains(where: { $0.agencyOrgID == orgID }) else { return false }
        guard let access = clientAccess[orgID] else { return true }
        return access == "full"
    }

    /// Drops everything read for an earlier member, sign-in, server or scope.
    func clear() {
        generation += 1
        providers = []
        clients = []
        clientAccess = [:]
        given = []
        givenAccess = [:]
        rows = []
        next = ""
        loaded = false
        loadingMore = false
        issue = nil
        context = nil
        pages = 1
        followed = []
    }

    func fetchProviders(_ api: APIClient, _ session: SessionStore) async throws {
        let here = await MigrationContext.current(session, scope)
        let list: WorkspaceValue = try await here.bound(session) { try await api.get(self.scope.base + "/providers") }
        try Task.checkCancellation()
        guard here.shown(session), context == nil || context == here else { throw RequestScopeError.workspaceChanged }
        providers = list.record.rows("data")
    }

    func load(_ api: APIClient, _ session: SessionStore) async {
        let here = await MigrationContext.current(session, scope)
        guard here.userID != nil, here.shown(session) else {
            clear()
            return
        }
        if let context, context != here { clear() }
        generation += 1
        let request = generation
        let shownPages = pages
        let knownProviders = providers
        let knownClients = clients.isEmpty ? given : clients
        let base = scope.base
        let agency = scope.agencyID
        do {
            let result = try await here.bound(session) { () -> Snapshot in
                var providers = knownProviders
                if providers.isEmpty {
                    let list: WorkspaceValue = try await api.get(base + "/providers")
                    providers = list.record.rows("data")
                }
                var clients = knownClients
                if let agency, clients.isEmpty {
                    let list: WorkspaceValue = try await api.get("agency/\(agency)/clients")
                    clients = list.record.rows("data")
                }
                // A refresh fetches the pages already shown, never following one cursor twice.
                var page = try await WorkspaceQuery(base).fetch(api)
                var seen: Set<String> = []
                var fetched = 1
                while fetched < shownPages, !page.next.isEmpty {
                    try Task.checkCancellation()
                    let cursor = page.next
                    guard seen.insert(cursor).inserted else { throw WorkspaceQuery.repeatedCursor }
                    let more = try await WorkspaceQuery(base).fetch(api, cursor: cursor)
                    page.rows += more.rows
                    page.next = more.next
                    fetched += 1
                }
                return Snapshot(providers: providers, clients: clients, rows: page.rows, next: page.next, pages: fetched, followed: seen)
            }
            try Task.checkCancellation()
            guard request == generation, here.shown(session) else { return }
            providers = result.providers
            clients = result.clients
            if clientAccess.isEmpty { clientAccess = givenAccess }
            rows = Self.unique(result.rows)
            next = result.next
            pages = result.pages
            followed = result.followed
            context = here
            loaded = true
            issue = nil
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            fail(error)
        }
    }

    func loadMore(_ api: APIClient, _ session: SessionStore) async {
        guard !next.isEmpty, !loadingMore, let context, context.shown(session) else { return }
        let cursor = next
        if followed.contains(cursor) {
            issue = WorkspaceQuery.repeatedCursor.message
            return
        }
        let request = generation
        let base = scope.base
        loadingMore = true
        defer { if request == generation { loadingMore = false } }
        do {
            let page = try await context.bound(session) { try await WorkspaceQuery(base).fetch(api, cursor: cursor) }
            let here = await MigrationContext.current(session, scope)
            guard !Task.isCancelled, request == generation, here == context, cursor == next else { return }
            followed.insert(cursor)
            // An empty or repeated page still moves the cursor on; a cycle is caught on the next tap, not looped.
            rows = Self.unique(rows + page.rows)
            next = page.next
            pages += 1
            issue = nil
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            fail(error)
        }
    }

    private struct Snapshot: Sendable {
        var providers: [WorkspaceDocument]
        var clients: [WorkspaceDocument]
        var rows: [WorkspaceDocument]
        var next: String
        var pages: Int
        var followed: Set<String>
    }

    /// A transient failure keeps the rows up as stale; a refusal or a changed scope takes them down.
    private func fail(_ error: Error) {
        if Self.transient(error) {
            issue = error.localizedDescription
        } else {
            clear()
            issue = error.localizedDescription
        }
    }

    static func transient(_ error: Error) -> Bool {
        switch error {
        case let failure as APIError:
            switch failure {
            case .network, .rateLimited, .decoding: return true
            case .server(let status, _): return status >= 500 || status == 408
            case .unauthorized, .notConfigured: return false
            }
        case is WorkspaceIssue, is URLError: return true
        default: return false
        }
    }

    private static func unique(_ rows: [WorkspaceDocument]) -> [WorkspaceDocument] {
        var seen: Set<String> = []
        return rows.filter { $0.recordID.isEmpty || seen.insert($0.recordID).inserted }
    }
}

private struct MigrationHomeView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var store: MigrationStore
    @State private var revision = 0
    @State private var confirmCancel: WorkspaceDocument?
    @State private var confirmRemove: WorkspaceDocument?
    @State private var action = WorkspaceAction()

    init(scope: MigrationScope, givenClients: [WorkspaceDocument], clientAccess: [String: String]) {
        _store = State(initialValue: MigrationStore(scope: scope, clients: givenClients, clientAccess: clientAccess))
    }

    private struct Key: Equatable {
        let user: String?
        let org: String?
        let revision: Int
    }

    var body: some View {
        List {
            Section {
                Text(store.scope.isAgency
                     ? "Bring every client over from another outreach tool in one pass. Each source workspace lands in a client workspace you choose or a new one named after it."
                     : "Paste an API key, see what Warmbly found, choose what comes over.")
                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                NavigationLink {
                    MigrationNewView(store: store, initialProvider: nil)
                } label: {
                    Label("Start a migration", systemImage: "arrow.right.arrow.left")
                }
                .disabled(store.providers.isEmpty)
            } footer: {
                Text("Campaigns arrive as drafts and never launch on their own, so pause them in the old tool before you launch them here.")
            }
            if !store.providers.isEmpty {
                Section("Move from") {
                    ForEach(WorkspaceKeyedRow.key(store.providers)) { item in
                        NavigationLink {
                            MigrationNewView(store: store, initialProvider: item.row.text("id"))
                        } label: {
                            WorkspaceRow(item.row.text("label", item.row.text("id")), kindsLine(item.row),
                                         symbol: "shippingbox", color: WTheme.special)
                        }
                    }
                }
            }
            if let issue = store.issue {
                Section {
                    Label(store.isStale ? "Couldn’t refresh, so this is the list as last loaded. \(issue)" : issue,
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(store.isStale ? WTheme.warning : WTheme.negative)
                    Button("Try again") { revision += 1 }
                }
            }
            Section("Migrations") {
                if store.loaded, store.rows.isEmpty {
                    Text("No migrations yet.").foregroundStyle(.secondary)
                }
                ForEach(WorkspaceKeyedRow.key(store.rows)) { item in
                    historyRow(item.row)
                }
                if !store.next.isEmpty {
                    Button {
                        Task { await store.loadMore(env.api, env.session) }
                    } label: {
                        if store.loadingMore { ProgressView() } else { Text("Load more") }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if !store.loaded, store.issue == nil { ProgressView() } }
        .navigationTitle("Migrate")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Key(user: env.session.user?.id, org: store.scope.isAgency ? nil : env.session.currentOrgID, revision: revision)) {
            await store.load(env.api, env.session)
            while store.active, store.issue == nil, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await store.load(env.api, env.session)
            }
        }
        .refreshable { await store.load(env.api, env.session) }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
        .confirmationDialog("Cancel this migration?", isPresented: Binding(get: { confirmCancel != nil }, set: { if !$0 { confirmCancel = nil } }),
                            titleVisibility: .visible, presenting: confirmCancel) { m in
            Button("Cancel migration", role: .destructive) {
                action.run({ try await env.api.change(.post, store.scope.path(m.recordID, "cancel")) }, in: env.session.currentOrgID)
            }
            Button("Keep running", role: .cancel) {}
        } message: { m in
            Text("What came over so far stays, and the rest is left in \(store.toolLabel(m)).")
        }
        .confirmationDialog("Remove from the list?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
                            titleVisibility: .visible, presenting: confirmRemove) { m in
            Button("Remove", role: .destructive) {
                action.run({ try await env.api.change(.delete, store.scope.path(m.recordID)) }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Everything it brought over stays. Its stored key is deleted.")
        }
        .workspaceAction(action)
    }

    private func kindsLine(_ provider: WorkspaceDocument) -> String {
        let kinds = Set(provider.strings("kinds"))
        return MigrationKind.allCases.filter { kinds.contains($0.rawValue) }.map(\.label).joined(separator: ", ")
    }

    @ViewBuilder private func historyRow(_ m: WorkspaceDocument) -> some View {
        let status = m.text("status")
        let running = status == "running"
        NavigationLink {
            MigrationDetailView(store: store, id: m.recordID)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(store.toolLabel(m)).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                    TransferStatusLabel(status: status, label: MigrationStatus.label(status))
                    Spacer(minLength: 0)
                }
                Text(detail(m)).font(.subheadline).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
                HStack(spacing: 8) {
                    Text(TransferFormat.when(m.text("created_at")))
                    if m.migrationFollowups > 0, !running {
                        Text(MigrationText.plural(m.migrationFollowups, "follow-up")).foregroundStyle(WTheme.warning)
                    }
                }
                .font(.footnote).foregroundStyle(WTheme.inkTertiary)
            }
            .padding(.vertical, 3)
        }
        .swipeActions {
            if running {
                Button("Cancel", systemImage: "stop.circle") { confirmCancel = m }.tint(WTheme.warning)
            } else if status != "scanning" {
                Button("Remove", systemImage: "trash", role: .destructive) { confirmRemove = m }
            }
        }
        .contextMenu {
            if running { Button("Cancel migration", systemImage: "stop.circle") { confirmCancel = m } }
            if !running, status != "scanning" {
                Button("Remove from list", systemImage: "trash", role: .destructive) { confirmRemove = m }
            }
        }
    }

    private func detail(_ m: WorkspaceDocument) -> String {
        switch m.text("status") {
        case "ready": return "Scanned \(MigrationText.plural(m.rows("inventory").count, "workspace")), waiting for you to choose what to bring"
        case "scanning": return "Reading the account"
        default:
            let summary = m.migrationCountsSummary
            if !summary.isEmpty { return summary }
            return m.text("status") == "failed" ? m.text("error", "Stopped before anything came over") : "Nothing brought over yet"
        }
    }
}

// MARK: - New migration

/// Picks a tool and its key; keys stay in memory only and an unanswered request is resent unchanged under its key.
private struct MigrationNewView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: MigrationStore
    @State private var providerID: String?
    @State private var credentials: [[String: String]] = [[:]]
    @State private var issue: String?
    @State private var nudged = false
    /// The last request built, reused for a fresh-sign-in retry of the same bytes.
    @State private var submission: MigrationSubmission?
    /// A request that went out and got no definite answer: it may already have created a scan.
    @State private var pending: MigrationPending?
    @State private var startingOver = false
    @State private var createdID: String?
    @State private var discarding = false
    @State private var action = WorkspaceAction()

    /// `toolmigrate.maxKeys`.
    private static let maxKeys = 50

    init(store: MigrationStore, initialProvider: String?) {
        self.store = store
        _providerID = State(initialValue: initialProvider)
    }

    private var provider: WorkspaceDocument? { providerID.flatMap(store.provider) }
    private var typed: Bool { MigrationCredentials.typed(credentials, provider) }
    private var blocker: String? {
        guard let provider else { return "Choose the tool you are moving from." }
        if credentials.count > Self.maxKeys { return "At most \(Self.maxKeys) keys go in one migration." }
        return MigrationCredentials.issue(credentials, provider)
    }

    var body: some View {
        if let createdID {
            MigrationDetailView(store: store, id: createdID)
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            Section("Tool") {
                if store.providers.isEmpty {
                    Text(store.loaded ? "No tools are available on this instance." : "Loading tools").foregroundStyle(.secondary)
                }
                Picker("Moving from", selection: Binding(get: { providerID ?? "" }, set: { pick($0) })) {
                    if providerID == nil { Text("Choose").tag("") }
                    ForEach(WorkspaceKeyedRow.key(store.providers)) { item in
                        Text(item.row.text("label", item.row.text("id"))).tag(item.row.text("id"))
                    }
                }
                .disabled(store.providers.isEmpty || pending != nil)
            }
            if let pending {
                pendingSection(pending)
            }
            if let provider {
                Section {
                    if !provider.text("key_help").isEmpty {
                        Text(provider.text("key_help")).font(.subheadline)
                    }
                    if let url = URL(string: provider.text("key_url")), url.scheme == "https" {
                        Link("Open \(provider.text("label")) to find it", destination: url)
                    }
                }
                ForEach(Array(credentials.indices), id: \.self) { index in
                    Section {
                        ForEach(WorkspaceKeyedRow.key(provider.rows("fields"))) { item in
                            CredentialField(field: item.row, value: binding(index, item.row.text("key")))
                        }
                        if credentials.count > 1 {
                            Button("Remove key \(index + 1)", role: .destructive) {
                                edit { $0.remove(at: index) }
                            }
                        }
                    } header: {
                        Text(credentials.count > 1 ? "Key \(index + 1)" : "API key")
                    }
                }
                if provider.flag("multi_key") {
                    Section {
                        Button("Add another workspace key", systemImage: "plus") {
                            edit { $0.append(MigrationCredentials.empty(provider)) }
                        }
                        .disabled(credentials.count >= Self.maxKeys)
                    } footer: {
                        Text("\(provider.text("label")) issues one key per workspace, up to \(Self.maxKeys) in one migration. " + (store.scope.isAgency
                            ? "Add one for each client you are moving, and map each to a client next."
                            : "Add one for each workspace you want brought into this one."))
                    }
                }
                Section {
                    Button(pending == nil ? "Connect and scan" : "Send the same request again") {
                        if blocker == nil { create(fresh: false) } else { nudged = true }
                    }
                    // Checked at the tap; the send checks the key again before it goes out.
                    .disabled(pending?.resendable == false)
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    }
                } footer: {
                    if nudged, let blocker {
                        Text(blocker).foregroundStyle(WTheme.negative)
                    } else {
                        Text("Warmbly only reads from \(provider.text("label")). The key is kept encrypted while the migration runs and deleted when it finishes or is canceled. Nothing changes here until you start.")
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("New migration")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(typed || action.busy)
        .toolbar {
            if typed, !action.busy {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Back", systemImage: "chevron.backward") { discarding = true }
                }
            }
        }
        .confirmationDialog("Discard these keys?", isPresented: $discarding, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { clearAndLeave() }
            Button("Keep editing", role: .cancel) {}
        } message: {
            Text(pending == nil
                 ? "Nothing has been read from \(provider?.text("label") ?? "the other tool") yet."
                 : "The last attempt may already have created a scan. It stays in the migration list if it did.")
        }
        .confirmationDialog("Send as a new request?", isPresented: $startingOver, titleVisibility: .visible) {
            Button("Send as new") { create(fresh: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("If the earlier attempt went through, this creates a second scan of \(provider?.text("label") ?? "the other tool"). Check the migration list first if you are not sure.")
        }
        .onAppear {
            if let provider, credentials == [[:]] { credentials = [MigrationCredentials.empty(provider)] }
        }
        .onChange(of: store.providers.count) {
            if let provider, credentials == [[:]] { credentials = [MigrationCredentials.empty(provider)] }
        }
        .onChange(of: env.session.currentOrgID) { if !store.scope.isAgency { clearAndLeave() } }
        .onChange(of: env.session.user?.id) { clearAndLeave() }
        .onChange(of: env.session.phase) { if env.session.phase != .ready { clearAndLeave() } }
        .workspaceAction(action)
    }

    @ViewBuilder private func pendingSection(_ pending: MigrationPending) -> some View {
        Section {
            Label(pending.message, systemImage: "questionmark.circle").foregroundStyle(WTheme.warning)
            Button("Check the migration list", systemImage: "list.bullet") { checkList() }
                .frame(minHeight: 44)
            Button("Send as a new request", systemImage: "arrow.clockwise", role: .destructive) {
                if blocker == nil { startingOver = true } else { nudged = true }
            }
            .frame(minHeight: 44)
        } header: {
            Text("No answer yet")
        } footer: {
            Text(pending.retryNote)
        }
    }

    private func binding(_ index: Int, _ key: String) -> Binding<String> {
        Binding(
            get: { credentials.indices.contains(index) ? credentials[index][key] ?? "" : "" },
            set: { value in edit { if $0.indices.contains(index) { $0[index][key] = value } } }
        )
    }

    /// A changed key makes a different request, which never reuses the earlier one's idempotency key.
    private func edit(_ change: (inout [[String: String]]) -> Void) {
        change(&credentials)
        issue = nil
    }

    private func pick(_ id: String) {
        guard !id.isEmpty, id != providerID, pending == nil else { return }
        providerID = id
        credentials = [MigrationCredentials.empty(store.provider(id))]
        issue = nil
        nudged = false
        submission = nil
    }

    /// Clears every typed key and the request bytes that carry them.
    private func forget() {
        credentials = [[:]]
        submission = nil
        pending = nil
        issue = nil
    }

    private func clearAndLeave() {
        forget()
        dismiss()
    }

    private func checkList() {
        forget()
        Task { await store.load(env.api, env.session) }
        dismiss()
    }

    private func create(fresh: Bool) {
        guard let provider, !action.busy else { return }
        let body: WorkspaceDocument = [
            "provider": .string(provider.text("id")),
            "credentials": MigrationCredentials.body(credentials),
        ]
        let path = store.scope.base
        let scope = store.scope
        if fresh {
            pending = nil
            submission = nil
        }
        issue = nil
        action.run({
            let here = await MigrationContext.current(env.session, scope)
            let data = try MigrationRequest.encode(body)
            let request: MigrationSubmission
            if let pending {
                request = try pending.reuse(path: path, body: data, context: here,
                                            changed: "The keys or account changed since the attempt with no answer. Check the migration list, or send it as a new request.",
                                            check: "Check the migration list, or send it as a new request.")
            } else if let submission, submission.repeats(path: path, body: data, context: here), submission.live {
                request = submission
            } else {
                request = MigrationSubmission(path: path, body: data, context: here)
            }
            submission = request
            do {
                let created = try await here.bound(env.session) { try await MigrationRequest.send(env.api, request) }
                guard here.shown(env.session) else { return }
                forget()
                createdID = created.recordID
            } catch {
                // A fresh sign-in is asked before the key is read; its retry sends this same submission.
                if MigrationRequest.needsReauth(error) { throw error }
                let outcome: MigrationOutcome = error is CancellationError ? .askAgain : MigrationRequest.outcome(error)
                switch outcome {
                case .refused:
                    // Answered for this key and not created: the next attempt is a new request.
                    submission = nil
                    pending = nil
                    issue = error.localizedDescription
                case .held:
                    // Nothing ran now; the same submission stays for the next try, and an earlier uncertainty with it.
                    issue = error.localizedDescription + (pending == nil ? "" : " The earlier attempt may still have created a scan.")
                case .askAgain, .unknown:
                    guard here.shown(env.session) else { return }
                    pending = MigrationPending(submission: request,
                                               message: "Warmbly couldn't confirm whether the scan was created. \(error.localizedDescription)",
                                               answerable: outcome == .askAgain && pending?.answerable != false)
                }
                if error is CancellationError { throw error }
            }
        }, in: scope.isAgency ? nil : env.session.currentOrgID)
    }
}

private struct CredentialField: View {
    let field: WorkspaceDocument
    @Binding var value: String

    var body: some View {
        let label = field.text("label", field.text("key").workspaceLabel) + (field.flag("optional") ? "" : " *")
        let options = field.strings("options")
        VStack(alignment: .leading, spacing: 6) {
            if options.isEmpty {
                Text(label).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Group {
                    if field.flag("secret") {
                        SecureField(field.text("placeholder", label), text: $value)
                    } else {
                        TextField(field.text("placeholder", label), text: $value)
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            } else {
                Picker(label, selection: $value) {
                    if field.flag("optional") { Text("Default").tag("") }
                    ForEach(options, id: \.self) { Text($0).tag($0) }
                }
            }
            if !field.text("help").isEmpty {
                Text(field.text("help")).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - One migration

/// Follows one migration; a start with no answer is resent unchanged under its key until reloaded or restarted.
private struct MigrationDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: MigrationStore
    let id: String
    @State private var migration: WorkspaceDocument?
    @State private var context: MigrationContext?
    @State private var issue: String?
    @State private var revision = 0
    @State private var choices: MigrationChoices?
    @State private var mapping: [String: MigrationDestination]?
    @State private var touched = false
    @State private var startSubmission: MigrationSubmission?
    @State private var startPending: MigrationPending?
    @State private var leaving = false
    @State private var action = WorkspaceAction()

    private struct Key: Equatable {
        let id: String
        let user: String?
        let revision: Int
    }

    private var provider: WorkspaceDocument { store.provider(migration?.text("provider") ?? "") ?? [:] }
    private var label: String { provider.text("label", migration?.text("label") ?? "the other tool") }
    private var dirty: Bool { migration?.text("status") == "ready" && (touched || startPending != nil) }

    var body: some View {
        Group {
            if let migration {
                content(migration)
            } else if let issue {
                ContentUnavailableView {
                    Label("Couldn't load", systemImage: "exclamationmark.triangle")
                } description: { Text(issue) } actions: {
                    Button("Try again") { revision += 1 }
                }
            } else {
                ProgressView()
            }
        }
        .safeAreaInset(edge: .top) {
            if migration != nil, let issue {
                HStack(spacing: 10) {
                    Label("Couldn\u{2019}t refresh, so this is the migration as last loaded. \(issue)", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                    Spacer(minLength: 0)
                    Button("Retry") { revision += 1 }.font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(.bar)
            }
        }
        .navigationTitle(label == "the other tool" ? "Migration" : "From \(label)")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(dirty || action.busy)
        .toolbar {
            if dirty, !action.busy {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Back", systemImage: "chevron.backward") { leaving = true }
                }
            }
        }
        .confirmationDialog("Close without starting?", isPresented: $leaving, titleVisibility: .visible) {
            Button("Close", role: .destructive) { dismiss() }
            Button("Keep choosing", role: .cancel) {}
        } message: {
            Text(startPending == nil
                 ? "The scan stays in your list, but the choices made here are lost."
                 : "The last start had no answer and may be running. Open it from the migration list to check.")
        }
        .task(id: Key(id: id, user: env.session.user?.id, revision: revision)) {
            await load()
            while let status = migration?.text("status"), MigrationStatus.active(status), issue == nil, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await load()
            }
        }
        .refreshable { await load() }
        .onChange(of: env.session.currentOrgID) { if !store.scope.isAgency { forgetAndLeave() } }
        .onChange(of: env.session.user?.id) { forgetAndLeave() }
        .onChange(of: env.session.phase) { if env.session.phase != .ready { forgetAndLeave() } }
        .workspaceAction(action)
    }

    private func forgetAndLeave() {
        drop()
        dismiss()
    }

    /// Everything read or chosen for this migration; nothing of it outlives the scope it was read in.
    private func drop() {
        migration = nil
        context = nil
        choices = nil
        mapping = nil
        touched = false
        startSubmission = nil
        startPending = nil
    }

    private func load() async {
        let here = await MigrationContext.current(env.session, store.scope)
        guard here.shown(env.session) else { return }
        if let context, context != here { drop() }
        let path = store.scope.path(id)
        do {
            let record = try await here.bound(env.session) { () -> WorkspaceDocument in
                let value: WorkspaceValue = try await env.api.get(path)
                return value.record
            }
            try Task.checkCancellation()
            guard here.shown(env.session) else { return }
            guard record.recordID == id else { throw MigrationRequest.unreadable }
            migration = record
            context = here
            issue = nil
            // A start that went through, or a migration that moved on, settles any start still waiting for an answer.
            if record.text("status") != "ready" {
                startPending = nil
                startSubmission = nil
            }
            if record.text("status") == "ready" {
                if provider.isEmpty { try await store.fetchProviders(env.api, env.session) }
                guard !provider.isEmpty else {
                    throw WorkspaceIssue("This server doesn\u{2019}t currently list the tool used for this scan. Try again when it\u{2019}s available.")
                }
                if choices == nil { choices = MigrationChoices(provider: provider) }
                if store.scope.isAgency, mapping == nil {
                    mapping = MigrationMapping.initial(record, clients: store.clients.filter { store.canTarget($0.agencyOrgID) }, fallback: label)
                }
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            // A refusal (gone, no longer allowed, another scope) takes the migration and its choices down.
            if !MigrationStore.transient(error) { drop() }
            issue = error.localizedDescription
        }
    }

    @ViewBuilder private func content(_ m: WorkspaceDocument) -> some View {
        let status = m.text("status")
        if MigrationStatus.started(m) {
            MigrationRunView(store: store, migration: m, label: label) { updated in
                guard updated.recordID == id else { return }
                migration = updated
                revision += 1
            }
        } else if status == "scanning" {
            List {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Reading your \(label) account").font(.body.weight(.medium))
                    }
                    Text("Counting mailboxes, campaigns, leads and blocked addresses. Nothing is brought over until you choose.")
                        .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    if !m.rows("inventory").isEmpty {
                        Text("\(MigrationText.plural(m.rows("inventory").count, "workspace")) read so far").font(.footnote)
                    }
                }
            }
        } else if status == "failed" {
            List {
                Section {
                    Label(m.text("error", "The scan did not finish."), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                    Text("Check the key and start a new migration.").font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                }
                Section {
                    WorkspaceButton("Remove from the list", symbol: "trash", destructive: true,
                                    confirmation: "Remove this migration? Its stored key is deleted.") {
                        try await env.api.change(.delete, store.scope.path(id))
                        dismiss()
                    }
                }
            }
        } else if let choices {
            MigrationPreviewForm(
                store: store, migration: m, provider: provider, label: label,
                choices: Binding(get: { self.choices ?? choices }, set: { self.choices = $0; touched = true }),
                mapping: Binding(get: { mapping ?? [:] }, set: { mapping = $0; touched = true }),
                pending: startPending?.message,
                pendingNote: startPending?.retryNote ?? "",
                resendable: startPending?.resendable ?? true,
                problem: { startProblem(m, self.choices ?? choices) },
                start: { start(fresh: false) },
                startFresh: { start(fresh: true) },
                reload: { revision += 1 },
                changeKeys: changeKeys
            )
        } else if let issue {
            ContentUnavailableView {
                Label("Couldn\u{2019}t load migration options", systemImage: "exclamationmark.triangle")
            } description: { Text(issue) } actions: {
                Button("Try again") { revision += 1 }
            }
        } else {
            ProgressView()
        }
    }

    /// Changing the keys after a scan discards it; the tool is read again from scratch.
    private func changeKeys() {
        guard startPending == nil else {
            action.error = "The last start had no answer and may be running. Check it before discarding the scan."
            return
        }
        action.run({
            try await env.api.change(.delete, store.scope.path(id))
            drop()
            dismiss()
        }, in: store.scope.isAgency ? nil : env.session.currentOrgID)
    }

    /// Rechecked on every start: the member's permissions now, the workspace's scope, and each chosen client.
    private func startProblem(_ m: WorkspaceDocument, _ choices: MigrationChoices) -> String? {
        if let issue = choices.issue(m) { return issue }
        if store.scope.isAgency {
            if let issue = MigrationMapping.issue(m, mapping ?? [:], fallback: label) { return issue }
            for destination in (mapping ?? [:]).values {
                if case .existing(let org) = destination, !store.canTarget(org) {
                    let name = store.clients.first { $0.agencyOrgID == org }?.text("name") ?? "A chosen client"
                    return "\(name) is no longer a client you have full access to. Choose another destination."
                }
            }
            return nil
        }
        let session = env.session
        if session.restricted { return "A migration writes across the whole workspace, so it needs access to all of it." }
        if !session.canAct(.manageContacts) { return "Migrating needs permission to manage contacts." }
        if choices.has(.campaigns), !session.canAct(.manageCampaigns) { return "Bringing campaigns over needs permission to manage campaigns." }
        if choices.has(.mailboxes), !session.canAct(.manageEmails) { return "Bringing mailboxes over needs permission to manage mailboxes." }
        return nil
    }

    private func start(fresh: Bool) {
        guard let m = migration, let choices, let context, !action.busy else { return }
        if let problem = startProblem(m, choices) {
            action.error = problem
            return
        }
        var body: WorkspaceDocument = ["options": .object(choices.options(m))]
        if store.scope.isAgency, let mapping { body["targets"] = .records(MigrationMapping.targets(m, mapping)) }
        let path = store.scope.path(id, "start")
        let scope = store.scope
        let migrationID = id
        if fresh {
            startPending = nil
            startSubmission = nil
        }
        action.run({
            let here = await MigrationContext.current(env.session, scope)
            guard here == context else {
                throw WorkspaceIssue("The account or workspace changed since this migration was loaded, so nothing was started.")
            }
            let data = try MigrationRequest.encode(body)
            let request: MigrationSubmission
            if let pending = startPending {
                request = try pending.reuse(path: path, body: data, context: here,
                                            changed: "The choices changed since the start with no answer. Reload to see whether it is running, or start it as a new request.",
                                            check: "Reload to see whether it is running, or start it as a new request.")
            } else if let last = startSubmission, last.repeats(path: path, body: data, context: here), last.live {
                request = last
            } else {
                request = MigrationSubmission(path: path, body: data, context: here)
            }
            startSubmission = request
            do {
                let updated = try await here.bound(env.session) {
                    try await MigrationRequest.send(env.api, request) { $0.recordID == migrationID }
                }
                guard here.shown(env.session), context == self.context else { return }
                startPending = nil
                startSubmission = nil
                touched = false
                // A later read already past the preview is kept; this answer only replaces the preview.
                if migration?.text("status") == "ready" { migration = updated }
                revision += 1
            } catch {
                if MigrationRequest.needsReauth(error) { throw error }
                let outcome: MigrationOutcome = error is CancellationError ? .askAgain : MigrationRequest.outcome(error)
                switch outcome {
                case .refused:
                    startSubmission = nil
                    startPending = nil
                    throw error
                case .held:
                    // Nothing started now; an earlier start with no answer still may have.
                    if startPending == nil { throw error }
                    throw WorkspaceIssue(error.localizedDescription + " The earlier start may still be running; reload to check.")
                case .askAgain, .unknown:
                    guard here.shown(env.session) else { return }
                    startPending = MigrationPending(submission: request,
                                                    message: "Warmbly couldn\u{2019}t confirm whether this migration started. \(error.localizedDescription)",
                                                    answerable: outcome == .askAgain && startPending?.answerable != false)
                    revision += 1
                }
                if error is CancellationError { throw error }
            }
        }, in: scope.isAgency ? nil : env.session.currentOrgID)
    }
}

// MARK: - Preview

private struct MigrationPreviewForm: View {
    let store: MigrationStore
    let migration: WorkspaceDocument
    let provider: WorkspaceDocument
    let label: String
    @Binding var choices: MigrationChoices
    @Binding var mapping: [String: MigrationDestination]
    /// Set while a start has no definite answer.
    let pending: String?
    let pendingNote: String
    /// The start with no answer may be sent again unchanged to ask for its answer.
    let resendable: Bool
    /// Permission and destination checks made again at the moment of starting.
    let problem: () -> String?
    let start: () -> Void
    let startFresh: () -> Void
    let reload: () -> Void
    let changeKeys: () -> Void
    @State private var nudged = false
    @State private var confirming = false
    @State private var confirmingFresh = false
    @State private var confirmingKeys = false
    /// The summary shown when the start was asked, so the dialog never changes under the member.
    @State private var summary = ""

    private var blocker: String? {
        if migration.rows("inventory").allSatisfy({ !$0.text("error").isEmpty }) {
            return "No workspace could be read. Change the key and try again."
        }
        if let issue = choices.issue(migration) { return issue }
        if store.scope.isAgency, let issue = MigrationMapping.issue(migration, mapping, fallback: label) { return issue }
        return problem()
    }

    var body: some View {
        Form {
            if let pending {
                Section {
                    Label(pending, systemImage: "questionmark.circle").foregroundStyle(WTheme.warning)
                    Button("Check whether it started", systemImage: "arrow.clockwise", action: reload)
                        .frame(minHeight: 44)
                    Button("Start as a new request", systemImage: "play", role: .destructive) {
                        if blocker == nil { ask(fresh: true) } else { nudged = true }
                    }
                    .frame(minHeight: 44)
                } header: {
                    Text("No answer yet")
                } footer: {
                    Text(pendingNote)
                }
            }
            let accounts = migration.rows("accounts").filter { !$0.text("name").isEmpty || !$0.text("email").isEmpty }
            if !accounts.isEmpty || !provider.strings("notes").isEmpty {
                Section {
                    if !accounts.isEmpty {
                        Text("Connected as " + accounts.map { $0.firstText(["name", "email"]) }.joined(separator: ", "))
                            .font(.subheadline)
                    }
                    ForEach(Array(provider.strings("notes").enumerated()), id: \.offset) { _, note in
                        Label(note, systemImage: "info.circle").font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
            kindsSection
            optionsSection
            if choices.has(.campaigns) {
                Section {
                    Label("Imported campaigns are drafts and never launch on their own. Pause each one in \(label) before you launch it here, so nobody is emailed twice.",
                          systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            }
            ForEach(WorkspaceKeyedRow.key(migration.rows("inventory"))) { item in
                MigrationWorkspaceSection(row: item.row, label: label, showCampaigns: choices.has(.campaigns), choices: $choices)
            }
            if store.scope.isAgency {
                MigrationMapSection(migration: migration, label: label, clients: store.clients,
                                    canTarget: store.canTarget, mapping: $mapping)
            }
            Section {
                Button(pending == nil ? "Start migration" : "Send the same start again") {
                    if blocker == nil { ask(fresh: false) } else { nudged = true }
                }
                .disabled(pending != nil && !resendable)
                Button("Change the keys", role: .destructive) { confirmingKeys = true }
                    .disabled(pending != nil)
            } footer: {
                if nudged, let blocker {
                    Text(blocker).foregroundStyle(WTheme.negative)
                } else {
                    Text("Nothing changes here until you start.")
                }
            }
        }
        .confirmationDialog("Start this migration?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Start migration") { if blocker == nil { start() } else { nudged = true } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(summary)
        }
        .confirmationDialog("Start as a new request?", isPresented: $confirmingFresh, titleVisibility: .visible) {
            Button("Start as new") { if blocker == nil { startFresh() } else { nudged = true } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("If the earlier start went through, this one is answered with the migration as it stands, and clients it already created are reused. " + summary)
        }
        .confirmationDialog("Change the keys?", isPresented: $confirmingKeys, titleVisibility: .visible) {
            Button("Discard this scan", role: .destructive, action: changeKeys)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This scan is discarded and you start again with new keys.")
        }
    }

    private func ask(fresh: Bool) {
        summary = MigrationSummary.start(migration, choices, mapping: store.scope.isAgency ? mapping : nil,
                                         clients: store.clients, label: label)
        if fresh { confirmingFresh = true } else { confirming = true }
    }

    private var kindsSection: some View {
        let supported = Set(provider.strings("kinds"))
        return Section("Bring over") {
            ForEach(MigrationKind.allCases) { kind in
                let available = supported.contains(kind.rawValue)
                let needsCampaigns = kind == .leads && !choices.has(.campaigns)
                Toggle(isOn: Binding(get: { available && choices.has(kind) }, set: { choices.set(kind, $0) })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(kind.label)
                        Text(!available ? "Not available through \(label)'s API. Export it from \(label) and import the CSV instead."
                             : needsCampaigns ? "Leads come over with their campaigns, so turn campaigns on first."
                             : kind.hint(provider))
                            .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                }
                .disabled(!available || needsCampaigns)
            }
        }
    }

    @ViewBuilder private var optionsSection: some View {
        if choices.has(.campaigns) || choices.has(.mailboxes) {
            Section("Options") {
                if choices.has(.campaigns) {
                    Toggle(isOn: $choices.skipFinished) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Skip finished campaigns")
                            Text("Leaves out campaigns \(label) marks completed or archived.").font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                }
                if choices.has(.mailboxes) {
                    Toggle(isOn: $choices.warmup) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Start warmup on connected mailboxes")
                            Text("Unless \(label) had warmup turned off for that mailbox.").font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                }
            }
        }
        if choices.has(.leads) {
            Section {
                Picker("Leads part way through a sequence", selection: $choices.inFlight) {
                    Text("Import without enrolling").tag("skip")
                    Text("Restart from step one").tag("restart")
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Leads part way through a sequence")
            } footer: {
                Text((choices.inFlight == "restart" ? "Sends the whole sequence again from the first step. " : "Adds them as contacts and leaves them out of the campaign. ")
                     + "Leads who replied, bounced, unsubscribed or finished the sequence are imported as contacts and never enrolled.")
            }
        }
    }
}

/// What one source workspace holds, and which of its campaigns come over.
private struct MigrationWorkspaceSection: View {
    let row: WorkspaceDocument
    let label: String
    let showCampaigns: Bool
    @Binding var choices: MigrationChoices

    var body: some View {
        let ws = row.object("workspace")
        let inventory = row.object("inventory")
        let summaries = inventory.rows("campaign_summaries")
        Section(MigrationText.source(ws.text("name"), label)) {
            if !row.text("error").isEmpty {
                Label(row.text("error"), systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
            } else {
                LabeledContent("Mailboxes", value: MigrationText.count(inventory.text("mailboxes")))
                LabeledContent("Campaigns", value: MigrationText.count(inventory.text("campaigns")))
                LabeledContent("Leads", value: MigrationText.count(inventory.text("leads")))
                LabeledContent("Blocklist", value: MigrationText.count(inventory.text("blocklist")))
                if showCampaigns, !summaries.isEmpty {
                    NavigationLink {
                        MigrationCampaignPicker(summaries: summaries, choices: $choices)
                    } label: {
                        LabeledContent("Campaigns to bring", value: "\(picked(summaries)) of \(summaries.count)")
                    }
                }
            }
        }
    }

    private func picked(_ summaries: [WorkspaceDocument]) -> Int {
        summaries.filter { !choices.excluded.contains($0.text("id")) && !(choices.skipFinished && MigrationText.finished($0.text("status"))) }.count
    }
}

private struct MigrationCampaignPicker: View {
    let summaries: [WorkspaceDocument]
    @Binding var choices: MigrationChoices

    private var pickable: [WorkspaceDocument] {
        summaries.filter { !(choices.skipFinished && MigrationText.finished($0.text("status"))) }
    }

    var body: some View {
        List {
            Section {
                Button("Select all") { choices.excluded.subtract(pickable.map { $0.text("id") }) }
                Button("Select none") { choices.excluded.formUnion(pickable.map { $0.text("id") }) }
            }
            Section {
                ForEach(WorkspaceKeyedRow.key(summaries)) { item in
                    let s = item.row
                    let id = s.text("id")
                    let skipped = choices.skipFinished && MigrationText.finished(s.text("status"))
                    Toggle(isOn: Binding(
                        get: { !skipped && !choices.excluded.contains(id) },
                        set: { on in if on { choices.excluded.remove(id) } else { choices.excluded.insert(id) } }
                    )) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(s.text("name", "Untitled campaign"))
                            Text(line(s, skipped)).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                    .disabled(skipped)
                }
            }
        }
        .navigationTitle("Campaigns")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func line(_ s: WorkspaceDocument, _ skipped: Bool) -> String {
        var parts = [s.text("status").workspaceLabel]
        if let steps = Int(s.text("steps")), steps >= 0 { parts.append(MigrationText.plural(steps, "step")) }
        if let leads = Int(s.text("leads")), leads >= 0 { parts.append(MigrationText.plural(leads, "lead")) }
        if skipped { parts.append("skipped as finished") }
        return parts.joined(separator: ", ")
    }
}

/// Agency only: which client workspace each source workspace lands in.
private struct MigrationMapSection: View {
    let migration: WorkspaceDocument
    let label: String
    let clients: [WorkspaceDocument]
    /// Clients the caller may land a migration in; the others are listed but cannot be chosen.
    let canTarget: (String) -> Bool
    @Binding var mapping: [String: MigrationDestination]

    var body: some View {
        Section {
            ForEach(WorkspaceKeyedRow.key(migration.rows("inventory"))) { item in
                destinationRow(item.row)
            }
        } header: {
            Text("Clients")
        } footer: {
            Text("Each \(label) workspace lands in one client workspace. New clients are created when the migration starts and count toward your agency's client limit.")
        }
    }

    @ViewBuilder private func destinationRow(_ row: WorkspaceDocument) -> some View {
        let ws = row.object("workspace")
        let key = ws.migrationWorkspaceKey
        let name = MigrationText.source(ws.text("name"), label)
        let current = mapping[key] ?? .skip
        VStack(alignment: .leading, spacing: 8) {
            Picker(name, selection: Binding(get: { encode(current) }, set: { value in
                switch value {
                case "new":
                    if case .new = current {} else { mapping[key] = .new(name) }
                case "skip": mapping[key] = .skip
                default: mapping[key] = .existing(String(value.dropFirst(4)))
                }
            })) {
                Text("New client workspace").tag("new")
                ForEach(Array(clients.filter { canTarget($0.agencyOrgID) }.sorted { $0.text("name") < $1.text("name") }.enumerated()), id: \.offset) { _, client in
                    Text(client.text("name", "Client")).tag("org:" + client.text("organization_id"))
                }
                // A client chosen earlier that the caller can no longer reach stays visible, so the picker never shows a blank.
                if case .existing(let org) = current, !canTarget(org) {
                    Text("No longer available").tag("org:" + org)
                }
                Text("Skip").tag("skip")
            }
            .disabled(!row.text("error").isEmpty)
            if case .new(let value) = current {
                TextField("Client name", text: Binding(get: { value }, set: { mapping[key] = .new(String($0.prefix(100))) }))
            }
            Text(row.text("error").isEmpty
                 ? "\(MigrationText.count(row.object("inventory").text("campaigns"))) campaigns, \(MigrationText.count(row.object("inventory").text("leads"))) leads, \(MigrationText.count(row.object("inventory").text("mailboxes"))) mailboxes"
                 : "Could not be read")
                .font(.footnote).foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.vertical, 2)
    }

    private func encode(_ destination: MigrationDestination) -> String {
        switch destination {
        case .new: "new"
        case .existing(let org): "org:" + org
        case .skip: "skip"
        }
    }
}

// MARK: - Run

/// Progress per target while it runs, then what came over and what is left to do.
private struct MigrationRunView: View {
    @Environment(AppEnvironment.self) private var env
    let store: MigrationStore
    let migration: WorkspaceDocument
    let label: String
    let updated: (WorkspaceDocument) -> Void
    @State private var action = WorkspaceAction()

    private var status: String { migration.text("status") }
    private var kinds: Set<String>? {
        let list = migration.object("options").strings("kinds")
        return list.isEmpty ? nil : Set(list)
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    TransferStatusLabel(status: status, label: MigrationStatus.label(status))
                    if status == "running" { ProgressView() }
                }
                Text(headline).font(.subheadline)
                if !migration.text("error").isEmpty {
                    Label(migration.text("error"), systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                }
                if status == "running" {
                    WorkspaceButton("Cancel migration", symbol: "stop.circle", destructive: true,
                                    confirmation: "Cancel this migration? What came over so far stays, and the rest is left in \(label).") {
                        updated(try await env.api.change(.post, store.scope.path(migration.recordID, "cancel")).record)
                    }
                }
            }
            if kinds?.contains("campaigns") ?? true {
                Section {
                    Label("Imported campaigns are drafts and never launch on their own. Pause each one in \(label) before you launch it here, so nobody is emailed twice.",
                          systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            }
            if !migration.migrationMissingSenders.isEmpty, status != "running" {
                Section {
                    Text("\(MigrationText.plural(migration.migrationMissingSenders.count, "campaign")) could not find senders here yet. Connect those mailboxes, then link them again.")
                        .font(.subheadline)
                    Button("Link senders again", systemImage: "link") { linkSenders() }
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                }
            }
            ForEach(WorkspaceKeyedRow.key(migration.rows("targets"))) { item in
                MigrationTargetSection(target: item.row, migration: migration, label: label, kinds: kinds,
                                       agency: store.scope.isAgency, multiple: migration.rows("targets").count > 1)
            }
        }
        .listStyle(.insetGrouped)
        .workspaceAction(action)
    }

    private var headline: String {
        switch status {
        case "running": "Bringing your \(label) data over. It keeps running if you leave."
        case "completed": "Finished bringing your \(label) data over."
        case "canceled": "Canceled. What came over before that stays."
        case "failed": "The migration stopped."
        default: "Starting."
        }
    }

    private func linkSenders() {
        let path = store.scope.path(migration.recordID, "link-senders")
        action.run({
            let next = try await env.api.change(.post, path).record
            updated(next)
            let left = next.migrationMissingSenders.count
            action.notice = left > 0
                ? "Linked what is connected. \(MigrationText.plural(left, "campaign")) still missing senders."
                : "Every campaign has its senders now."
        }, in: store.scope.isAgency ? nil : env.session.currentOrgID)
    }
}

private struct MigrationTargetSection: View {
    @Environment(AppEnvironment.self) private var env
    let target: WorkspaceDocument
    let migration: WorkspaceDocument
    let label: String
    let kinds: Set<String>?
    let agency: Bool
    let multiple: Bool

    private func has(_ kind: String) -> Bool { kinds?.contains(kind) ?? true }

    /// The workspace this target imported into: the client for an agency, else the workspace on screen.
    private var targetOrg: String? {
        AppLinkParser.uuid(target.text("organization_id")) ?? (agency ? nil : env.session.currentOrgID)
    }

    var body: some View {
        let counts = target.object("counts")
        let followup = target.object("followup")
        let reconnect = followup.rows("reconnect")
        Section {
            HStack(spacing: 8) {
                TransferStatusLabel(status: target.text("status"), label: MigrationStatus.label(target.text("status")))
                if target.text("status") == "running", let phase = MigrationKind(rawValue: target.text("phase")) {
                    Text("Importing \(phase.label.lowercased())").font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            }
            stats(counts)
            if !target.text("error").isEmpty {
                Label(target.text("error"), systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
            }
            ForEach(WorkspaceKeyedRow.key(followup.rows("campaigns"))) { item in
                let missing = item.row.strings("missing_senders")
                let summary = VStack(alignment: .leading, spacing: 3) {
                    Text(item.row.text("name", "Draft campaign")).font(.subheadline.weight(.medium))
                    Text(missing.isEmpty ? "Draft campaign to review" : "No mailbox here yet for \(missing.joined(separator: ", "))")
                        .font(.footnote).foregroundStyle(missing.isEmpty ? WTheme.inkSecondary : WTheme.warning)
                }
                // Opens the draft in the workspace it was imported into, asking before any switch.
                if let id = AppLinkParser.uuid(item.row.text("campaign_id")), let org = targetOrg {
                    AppLinkButton(.campaign(id: id), in: org, workspaceName: target.text("organization_name").isEmpty ? nil : target.text("organization_name")) {
                        summary
                    }
                } else {
                    summary
                }
            }
            if !reconnect.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Mailboxes to connect again").font(.subheadline.weight(.medium))
                    Text("These sign in with Google or Microsoft, or their password could not be read, so their owner connects them here.")
                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    ForEach(WorkspaceKeyedRow.key(reconnect)) { item in
                        Text("\(item.row.text("email")) · \(mailboxKind(item.row.text("kind")))").font(.footnote)
                    }
                }
                if agency, let org = targetOrg {
                    AppLinkButton(.mailboxes, in: org, workspaceName: target.text("organization_name").isEmpty ? nil : target.text("organization_name")) {
                        Label("Open mailboxes in \(target.text("organization_name", "the client"))", systemImage: "envelope")
                    }
                }
                if !agency, env.session.canAct(.manageEmails) {
                    MigrationConnectLink(reconnect: reconnect, label: label, warmup: migration.object("options").flag("warmup", true),
                                         targetOrg: target.text("organization_id"))
                }
            }
            if counts.int("mailboxes_queued") > 0 {
                Text("\(MigrationText.plural(counts.int("mailboxes_queued"), "mailbox", "mailboxes")) with saved passwords \(counts.int("mailboxes_queued") == 1 ? "is" : "are") connecting through a mailbox import. Follow it on the Mailboxes tab.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            if !followup.strings("notes").isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Did not carry over").font(.subheadline.weight(.medium))
                    ForEach(Array(followup.strings("notes").enumerated()), id: \.offset) { _, note in
                        Text("• " + note).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
        } header: {
            Text(heading)
        }
    }

    private var heading: String {
        let source = MigrationText.source(target.object("workspace").text("name"), migration.text("label", label))
        if agency { return "\(target.text("organization_name", "Client workspace")) · from \(source)" }
        return multiple ? source : "Result"
    }

    private func mailboxKind(_ kind: String) -> String {
        switch kind {
        case "google": "Google"
        case "microsoft": "Microsoft"
        case "smtp_imap": "IMAP / SMTP"
        default: kind.workspaceLabel
        }
    }

    @ViewBuilder private func stats(_ c: WorkspaceDocument) -> some View {
        if has("blocklist") { LabeledContent("Blocked", value: c.int("blocklist_imported").formatted()) }
        if has("mailboxes") {
            stat("Mailboxes", c.int("mailboxes_queued") + c.int("mailboxes_manual"),
                 c.int("mailboxes_manual") > 0 ? "\(c.int("mailboxes_manual")) to reconnect" : "")
        }
        if has("campaigns") {
            stat("Campaigns", c.int("campaigns_created"), c.int("campaigns_skipped") > 0 ? "\(c.int("campaigns_skipped")) skipped" : "")
        }
        if has("leads") {
            stat("Contacts", c.int("contacts_imported") + c.int("contacts_updated"),
                 c.int("contacts_updated") > 0 ? "\(c.int("contacts_updated")) updated" : "")
            LabeledContent("Enrolled", value: c.int("leads_enrolled").formatted())
            stat("Not enrolled", c.int("leads_not_enrolled") + c.int("leads_suppressed"),
                 c.int("leads_suppressed") > 0 ? "\(c.int("leads_suppressed")) suppressed" : "")
            if c.int("leads_failed") > 0 { LabeledContent("Failed", value: c.int("leads_failed").formatted()) }
        }
    }

    private func stat(_ title: String, _ value: Int, _ sub: String) -> some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 2) {
                Text(value.formatted())
                if !sub.isEmpty { Text(sub).font(.caption).foregroundStyle(WTheme.inkTertiary) }
            }
        } label: {
            Text(title)
        }
    }
}

/// A one-time owner sign-in connect link (a bearer secret), confirmed first, shown once and never kept.
private struct MigrationConnectLink: View {
    @Environment(AppEnvironment.self) private var env
    let reconnect: [WorkspaceDocument]
    let label: String
    let warmup: Bool
    /// The workspace the migration brought these mailboxes into.
    let targetOrg: String
    @State private var shown: Revealed?
    @State private var made = false
    @State private var asking = false
    @State private var submission: MigrationSubmission?
    @State private var pending: MigrationPending?
    @State private var action = WorkspaceAction()

    /// The ways in a migration's reconnect list maps to (`models.ConnectLinkProviders`).
    private static let ways: [String: (String, String)] = [
        "google": ("gmail", "Google"), "microsoft": ("outlook", "Microsoft"), "smtp_imap": ("smtp_imap", "IMAP and SMTP"),
    ]
    private static let days = 7

    struct Revealed: Identifiable {
        let id = UUID()
        let url: String
        let context: MigrationContext
    }

    private var providers: [String] {
        var out: [String] = []
        for row in reconnect {
            if let way = Self.ways[row.text("kind")]?.0, !out.contains(way) { out.append(way) }
        }
        return out.isEmpty ? ["gmail", "outlook", "smtp_imap"] : out
    }

    private var mailboxes: Int { min(500, max(1, reconnect.count)) }

    private var here: Bool { !targetOrg.isEmpty && targetOrg == env.session.currentOrgID && !env.session.isSwitchingOrganization }

    var body: some View {
        Group {
            if !here {
                Text("Open this workspace to make a connect link for these mailboxes.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            } else if let pending {
                VStack(alignment: .leading, spacing: 6) {
                    Label(pending.message, systemImage: "questionmark.circle").font(.footnote).foregroundStyle(WTheme.warning)
                    if pending.resendable {
                        Button("Try the same request again", systemImage: "arrow.clockwise") { create(fresh: false) }
                            .buttonStyle(.borderless).frame(minHeight: 44)
                    } else {
                        Text(pending.retryNote).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                    Button("Make a new link", systemImage: "link.badge.plus") { asking = true }
                        .buttonStyle(.borderless).frame(minHeight: 44)
                }
            } else if made {
                Text("Connect link made. Find it, see who used it or revoke it under Mailboxes, Client connect links.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            } else {
                Button("Create a connect link", systemImage: "link.badge.plus") { asking = true }
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
            }
        }
        .confirmationDialog("Create a connect link?", isPresented: $asking, titleVisibility: .visible) {
            Button("Create link") { create(fresh: pending != nil) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmation)
        }
        .sheet(item: $shown) { link in
            MailboxOneTimeLinkSheet(title: "Connect link", url: link.url,
                                    note: "Send it to the owners of these mailboxes. They sign in once each to connect them to this workspace.")
        }
        .onChange(of: env.session.currentOrgID) { forget() }
        .onChange(of: env.session.user?.id) { forget() }
        .workspaceAction(action)
    }

    private var confirmation: String {
        let ways = providers.compactMap { way in Self.ways.values.first { $0.0 == way }?.1 }
        let workspace = env.session.memberships.first { $0.organizationID == targetOrg }?.organization?.name ?? "this workspace"
        return (pending == nil ? "" : "The last attempt may already have made a link; check Client connect links first. ")
            + "Anyone with the link can connect up to \(MigrationText.plural(mailboxes, "mailbox", "mailboxes")) to \(workspace) with "
            + ListFormatter.localizedString(byJoining: ways) + " for \(Self.days) days, "
            + (warmup ? "with warmup starting on each. " : "with warmup off. ")
            + "They count toward the workspace's mailbox allowance. The link is shown once."
    }

    private func forget() {
        shown = nil
        submission = nil
        pending = nil
        asking = false
    }

    private func create(fresh: Bool) {
        guard here, !action.busy else { return }
        let body: WorkspaceDocument = [
            "label": .string(String("Reconnect from \(label)".prefix(100))),
            "providers": .strings(providers),
            "max_mailboxes": .integer(mailboxes),
            "expires_in_days": .integer(Self.days),
            "tag_ids": .array([]),
            "warmup": .bool(warmup),
        ]
        let asked = Set(providers)
        let org = targetOrg
        if fresh {
            pending = nil
            submission = nil
        }
        action.run({
            let ctx = await MigrationContext.current(env.session, MigrationScope(agencyID: nil))
            guard ctx.orgID == org else { throw RequestScopeError.workspaceChanged }
            let data = try MigrationRequest.encode(body)
            let request: MigrationSubmission
            if let pending {
                request = try pending.reuse(path: "emails/client-links", body: data, context: ctx,
                                            changed: "This link's settings changed since the attempt with no answer. Check Mailboxes, Client connect links, or make a new link.",
                                            check: "Check Mailboxes, Client connect links, or make a new link.")
            } else if let submission, submission.repeats(path: "emails/client-links", body: data, context: ctx), submission.live {
                request = submission
            } else {
                request = MigrationSubmission(path: "emails/client-links", body: data, context: ctx)
            }
            submission = request
            let created: WorkspaceDocument
            do {
                created = try await ctx.bound(env.session) {
                    try await MigrationRequest.send(env.api, request) { !$0.object("link").recordID.isEmpty }
                }
            } catch {
                if MigrationRequest.needsReauth(error) { throw error }
                let outcome: MigrationOutcome = error is CancellationError ? .askAgain : MigrationRequest.outcome(error)
                if outcome.mayHaveHappened {
                    if ctx.shown(env.session) {
                        pending = MigrationPending(submission: request,
                                                   message: "Warmbly couldn\u{2019}t confirm whether the link was made. Check Mailboxes, Client connect links before making another.",
                                                   answerable: outcome == .askAgain && pending?.answerable != false)
                    }
                    if error is CancellationError { throw error }
                    return
                }
                if outcome == .refused {
                    submission = nil
                    pending = nil
                    throw error
                }
                // Refused before the key was read: the same request stays, and so does an earlier uncertainty.
                throw pending == nil ? error : WorkspaceIssue(error.localizedDescription + " The earlier attempt may still have made a link.")
            }
            pending = nil
            submission = nil
            guard ctx.shown(env.session) else { return }
            made = true
            if let problem = Self.unusable(created, asked: asked, org: org) {
                throw WorkspaceIssue("The link was made but can\u{2019}t be used: \(problem) Revoke it under Mailboxes, Client connect links.")
            }
            shown = Revealed(url: created.text("url"), context: ctx)
        }, in: org)
    }

    /// Why a created link should not be handed out, or nil when it is active, for these ways in, not expired and has an address.
    private static func unusable(_ created: WorkspaceDocument, asked: Set<String>, org: String) -> String? {
        let link = created.object("link")
        let raw = created.text("url")
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), url.host?.isEmpty == false,
              scheme == "https" || (scheme == "http" && AppConfig.serverOrigin.lowercased().hasPrefix("http://")) else {
            return "the server didn\u{2019}t return a usable address."
        }
        if !link.text("organization_id").isEmpty, link.text("organization_id") != org {
            return "it belongs to another workspace."
        }
        if link.text("status") != "active" { return "it is \(link.text("status", "not active"))." }
        let allowed = Set(link.strings("allowed_providers"))
        if allowed.isEmpty || !allowed.isSubset(of: asked) { return "it allows different ways in than were asked for." }
        let expires = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(link.text("expires_at")))
            ?? (try? Date.ISO8601FormatStyle().parse(link.text("expires_at")))
        guard let expires, expires > .now else { return "it has already expired." }
        return nil
    }
}

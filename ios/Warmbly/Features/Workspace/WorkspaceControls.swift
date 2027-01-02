import Combine
import SwiftUI

extension Notification.Name {
    /// A workspace write finished; open lists refetch what they have loaded.
    static let workspaceDidChange = Notification.Name("WorkspaceDidChange")
}

/// What is open for editing or running right now, so a shell rebuild waits instead of discarding it.
@MainActor @Observable
final class WorkspaceActivity {
    static let shared = WorkspaceActivity()
    private(set) var editors = 0
    private(set) var running = 0

    var idle: Bool { editors == 0 && running == 0 }

    func editorOpened() { editors += 1 }
    func editorClosed() { editors = max(0, editors - 1) }
    fileprivate func started() { running += 1 }
    fileprivate func finished() { running = max(0, running - 1) }
}

/// A confirmed operation bound to its member, workspace and sign-in; cancelled on scope change, not on leaving.
@MainActor @Observable
final class WorkspaceAction {
    private(set) var busy = false
    var error: String?
    var notice: String?
    var reauth = false
    /// Attached by `.workspaceAction`; supplies the owner when a caller passes no workspace.
    @ObservationIgnored weak var session: SessionStore?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Which run owns the state; a run that was abandoned changes nothing when it ends.
    @ObservationIgnored private var runID = 0
    @ObservationIgnored private var pending: Pending?

    private struct Pending {
        var operation: @MainActor () async throws -> Void
        /// Who and where it was chosen; it never runs for another.
        var owner: WorkspaceOwner?
        /// The member who chose it, also when no workspace was open.
        var userID: String?
        /// The API sign-in it first ran under; a fresh-sign-in retry never goes out under a newer one.
        var identity: Int?
        var announce: Bool
    }

    /// The owner for a run chosen now in `org`, or nil when it is unbound (no session attached or no workspace open).
    private func owner(in org: String?) -> WorkspaceOwner? {
        guard let session, session.phase == .ready, let userID = session.user?.id,
              let open = session.currentOrgID else { return nil }
        return WorkspaceOwner(userID: userID, orgID: org ?? open)
    }

    /// `announce` tells open lists to refetch on success; a read such as an export passes false.
    func run(_ operation: @escaping @MainActor () async throws -> Void, in org: String? = nil, announce: Bool = true) {
        guard !busy else { return }
        // A fresh-sign-in request left by an earlier run is never inherited by this one.
        pending = nil
        reauth = false
        // Chosen for a workspace that is not the open one (or none is open now): nothing runs.
        if let org, let session, session.currentOrgID != org {
            error = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        start(Pending(operation: operation, owner: owner(in: org), userID: session?.user?.id, announce: announce))
    }

    private func start(_ work: Pending) {
        runID += 1
        let id = runID
        busy = true
        error = nil
        WorkspaceActivity.shared.started()
        let api = session?.api
        task = Task {
            defer {
                if id == runID {
                    busy = false
                    task = nil
                }
                WorkspaceActivity.shared.finished()
            }
            var work = work
            do {
                if work.identity == nil, let api { work.identity = await api.identity }
                try Task.checkCancellation()
                guard id == runID else { return }
                let bound = work
                try await WorkspaceContext.$identity.withValue(bound.identity) {
                    try await WorkspaceContext.$owner.withValue(bound.owner) { try await bound.operation() }
                }
                guard id == runID, !Task.isCancelled else { return }
                if work.announce { NotificationCenter.default.post(name: .workspaceDidChange, object: nil) }
            } catch let failure as APIError where failure.code == "reauth_required" {
                guard id == runID, !Task.isCancelled else { return }
                pending = work
                reauth = true
            } catch is CancellationError {
                return
            } catch RequestScopeError.signedOut {
                // The account it was chosen under is gone; there is no one left to tell.
                return
            } catch {
                guard id == runID, !Task.isCancelled else { return }
                // The reseller paused the workspace since it was read: its controls lock without waiting for a refresh.
                session?.notePartnerRefusal((error as? APIError)?.code, in: work.owner?.orgID)
                self.error = error.localizedDescription
            }
        }
    }

    /// Runs the operation that asked for a fresh sign-in again, for the same member, workspace, sign-in and announcement.
    func retry(in org: String? = nil) {
        guard let work = pending else { return }
        pending = nil
        let here = owner(in: org)
        guard !busy, work.userID == session?.user?.id, work.owner == nil || work.owner == here else {
            error = "The workspace changed, so nothing was done. Try again here if you still want to."
            return
        }
        start(work)
    }

    /// The reauth sheet closed without confirming. A retry that asked again keeps its new request.
    func cancel() {
        guard !reauth else { return }
        pending = nil
    }

    /// The member or workspace changed underneath it: what runs stops, and nothing waits on a sign-in.
    func abandon() {
        pending = nil
        reauth = false
        guard let task else { return }
        task.cancel()
        self.task = nil
        runID += 1
        busy = false
    }
}

extension View {
    func workspaceAction(_ action: WorkspaceAction) -> some View {
        modifier(WorkspaceActionModifier(action: action))
    }
}

private struct WorkspaceActionModifier: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Bindable var action: WorkspaceAction

    func body(content: Content) -> some View {
        content
            .disabled(action.busy)
            .overlay {
                if action.busy {
                    ProgressView().padding(20).glassEffect(in: Circle()).accessibilityLabel("Working")
                }
            }
            .sheet(isPresented: $action.reauth, onDismiss: action.cancel) {
                ReauthSheet(reason: "This change needs a recent sign-in.", actionTitle: "Confirm and continue") {
                    action.retry(in: env.session.currentOrgID)
                }
            }
            .onAppear { action.session = env.session }
            .onChange(of: env.session.currentOrgID) { action.abandon() }
            .onChange(of: env.session.user?.id) { action.abandon() }
            .alert(action.error == nil ? "Warmbly" : "Couldn't finish", isPresented: Binding(
                get: { action.error != nil || action.notice != nil },
                set: { if !$0 { action.error = nil; action.notice = nil } }
            )) {
                Button("OK") {}
            } message: { Text(action.error ?? action.notice ?? "") }
    }
}

struct WorkspaceButton: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    var symbol: String?
    var destructive = false
    var confirmation: String?
    let perform: @MainActor () async throws -> Void
    @State private var action = WorkspaceAction()
    /// The exact operation shown in the open confirmation, fixed when it was asked.
    @State private var asked: WorkspaceAsk<@MainActor () async throws -> Void>?

    init(_ title: String, symbol: String? = nil, destructive: Bool = false, confirmation: String? = nil,
         perform: @escaping @MainActor () async throws -> Void) {
        self.title = title
        self.symbol = symbol
        self.destructive = destructive
        self.confirmation = confirmation
        self.perform = perform
    }

    var body: some View {
        Button(role: destructive ? .destructive : nil) {
            if confirmation != nil || destructive {
                asked = WorkspaceAsk(perform, message: confirmation ?? "\(title)?", session: env.session)
            } else {
                action.run(perform, in: env.session.currentOrgID)
            }
        } label: {
            if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
        }
        // Inside a List row, a borderless button fires alone instead of with its neighbours.
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .confirmationDialog(asked?.message ?? "\(title)?", isPresented: Binding(
            get: { asked != nil },
            set: { if !$0 { asked = nil } }
        ), titleVisibility: .visible, presenting: asked) { ask in
            Button(title, role: destructive ? .destructive : nil) { confirm(ask) }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: env.session.currentOrgID) { asked = nil }
        .onChange(of: env.session.user?.id) { asked = nil }
        .workspaceAction(action)
    }

    /// Runs what the member confirmed, even if the row now shows another record, and only where it was asked.
    private func confirm(_ ask: WorkspaceAsk<@MainActor () async throws -> Void>) {
        asked = nil
        guard ask.current(env.session) else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        action.run(ask.value, in: ask.org)
    }
}

/// A confirmation's subject, fixed when it was asked, with the member and workspace it was asked in.
struct WorkspaceAsk<Value> {
    let value: Value
    let message: String
    let userID: String?
    let org: String?
    /// What the member could see and do when asked; a role or scope change since then voids the answer.
    let access: String

    @MainActor init(_ value: Value, message: String, session: SessionStore) {
        self.value = value
        self.message = message
        userID = session.user?.id
        org = session.currentOrgID
        access = session.shellIdentity
    }

    /// Whether the member, workspace and access it was asked under are still the current ones.
    @MainActor func current(_ session: SessionStore) -> Bool {
        session.user?.id == userID && session.currentOrgID == org && !session.isSwitchingOrganization
            && session.shellIdentity == access
    }

    static var outdated: String {
        "The workspace, account or your access changed after you were asked, so nothing was done. Try again if you still want to."
    }
}

@MainActor @Observable
final class WorkspaceLoad {
    private(set) var page: WorkspacePage?
    private(set) var issue: String?
    private(set) var loading = false
    private(set) var revision = 0
    /// The last failure was a further page; the rows already shown are still current.
    private(set) var failedMore = false
    /// The server pointed back at a page already read, so only a reload from the first page can continue.
    private(set) var restartNeeded = false
    /// Pages fetched past the first, so a refresh brings back as much as was shown.
    private var extraPages = 0
    private var generation = 0
    private var source: WorkspaceQuery?
    /// The query the rows on screen belong to, so a caller can tell them from a newer query's.
    var loadedQuery: WorkspaceQuery? { page == nil ? nil : source }
    /// The sign-in, member/workspace and access the rows on screen were read for.
    private var scope: ReadScope?
    /// Cursors already followed for the rows on screen, so a server that repeats one cannot loop or duplicate rows.
    private var followed: Set<String> = []

    private struct ReadScope: Equatable {
        let identity: Int
        let owner: WorkspaceOwner?
        /// The role, restriction and preview snapshot (`SessionStore.shellIdentity`), when the caller binds one.
        let access: String?
    }

    /// How a failed read leaves what is on screen.
    private enum Failure {
        /// Offline, timed out, throttled or a server fault: the rows stay, marked stale, and a retry may work.
        case transient
        /// Refused, gone, or read for another sign-in, server or workspace: the rows are no longer this member's to see.
        case revoked
        /// Cancelled; whoever cancelled it owns the screen now.
        case silent
    }

    private static func classify(_ error: Error) -> Failure {
        switch error {
        case is CancellationError:
            return .silent
        case is RequestScopeError:
            return .revoked
        case let failure as APIError:
            switch failure {
            case .network, .rateLimited, .decoding: return .transient
            case .server(let status, _): return status >= 500 || status == 408 ? .transient : .revoked
            case .unauthorized, .notConfigured: return .revoked
            }
        case is URLError, is WorkspaceIssue:
            return .transient
        default:
            return .revoked
        }
    }

    func reload() { revision += 1 }

    /// Drops the rows on screen and any read in flight, as when the member loses access to them.
    func reset() {
        generation += 1
        loading = false
        clear()
        issue = nil
    }

    /// Whether the rows on screen are from an earlier load that a later one failed to replace.
    var isStale: Bool { page != nil && issue != nil }

    /// Whether the rows on screen were read for `owner` (and `access`, when given); a screen hides them before its next load replaces them.
    func shows(_ owner: WorkspaceOwner?, access: String? = nil) -> Bool {
        guard let scope else { return true }
        return scope.owner == owner && (access == nil || scope.access == access)
    }

    /// `owner` binds requests to member and workspace (else sign-in); `access` keeps rows from outliving their access.
    func fetch(_ api: APIClient, _ query: WorkspaceQuery, more: Bool = false, owner: WorkspaceOwner? = nil, access: String? = nil) async {
        if query != source { clear(); source = query }
        if more, loading || page?.next.isEmpty != false { return }
        generation += 1
        let request = generation
        loading = true
        defer { if generation == request { loading = false } }
        let here = ReadScope(identity: await api.identity, owner: owner ?? WorkspaceContext.owner, access: access)
        guard request == generation, query == source else { return }
        if let scope, scope != here {
            // Clear rows from another scope rather than append this one's page to them, then read the first page.
            clear()
        }
        let cursor = more ? page?.next : nil
        if let cursor, followed.contains(cursor) {
            stopRepeating()
            return
        }
        do {
            var result = try await Self.bound(here) { try await query.fetch(api, cursor: cursor) }
            try Task.checkCancellation()
            guard request == generation, query == source else { return }
            if let cursor, let page {
                followed.insert(cursor)
                result.rows = page.rows + result.rows
                result.root = page.root
                extraPages += 1
            } else {
                extraPages = 0
                followed = []
            }
            let cycled = followed.contains(result.next)
            // A cursor back to any page already read ends the list here instead of offering it again.
            if cycled { result.next = "" }
            page = result
            scope = here
            issue = nil
            failedMore = false
            restartNeeded = false
            if cycled { stopRepeating() } else if result.incomplete { stopRepeating(WorkspaceQuery.incompletePage) }
        } catch where Self.repeats(error) && page != nil {
            guard request == generation, !Task.isCancelled else { return }
            stopRepeating()
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            fail(error, more: more)
        }
    }

    /// Refetches every page already shown and swaps them in at once, keeping the rows up meanwhile.
    func refresh(_ api: APIClient, _ query: WorkspaceQuery, owner: WorkspaceOwner? = nil, access: String? = nil) async {
        guard query == source, page != nil else { return await fetch(api, query, owner: owner, access: access) }
        generation += 1
        let request = generation
        let pages = extraPages
        loading = true
        defer { if generation == request { loading = false } }
        let here = ReadScope(identity: await api.identity, owner: owner ?? WorkspaceContext.owner, access: access)
        guard request == generation, query == source else { return }
        guard scope == here else {
            clear()
            return await fetch(api, query, owner: owner, access: access)
        }
        do {
            var result = try await Self.bound(here) { try await query.fetch(api, cursor: nil) }
            var seen: Set<String> = []
            var fetched = 0
            while fetched < pages, !result.next.isEmpty, !seen.contains(result.next) {
                // A newer load, a cancel or another query ends this one between pages.
                try Task.checkCancellation()
                guard request == generation, query == source else { return }
                let cursor = result.next
                seen.insert(cursor)
                let next = try await Self.bound(here) { try await query.fetch(api, cursor: cursor) }
                result.rows += next.rows
                result.next = next.next
                result.incomplete = next.incomplete
                fetched += 1
            }
            let cycled = seen.contains(result.next)
            if cycled { result.next = "" }
            try Task.checkCancellation()
            guard request == generation, query == source else { return }
            issue = nil
            failedMore = false
            restartNeeded = false
            extraPages = fetched
            followed = seen
            page = result
            if cycled { stopRepeating() } else if result.incomplete { stopRepeating(WorkspaceQuery.incompletePage) }
        } catch where Self.repeats(error) {
            guard request == generation, !Task.isCancelled else { return }
            stopRepeating()
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            fail(error, more: false)
        }
    }

    private func fail(_ error: Error, more: Bool) {
        switch Self.classify(error) {
        case .silent:
            return
        case .transient:
            failedMore = more && page != nil
        case .revoked:
            clear()
        }
        issue = error.localizedDescription
    }

    /// The rows read so far stay; the next attempt starts again from the first page.
    private func stopRepeating(_ reason: WorkspaceIssue = WorkspaceQuery.repeatedCursor) {
        if var shown = page {
            shown.next = ""
            page = shown
        }
        failedMore = false
        restartNeeded = true
        issue = reason.message
    }

    private static func repeats(_ error: Error) -> Bool {
        (error as? WorkspaceIssue)?.message == WorkspaceQuery.repeatedCursor.message
    }

    private func clear() {
        page = nil
        scope = nil
        extraPages = 0
        followed = []
        failedMore = false
        restartNeeded = false
    }

    /// The retry that fits the last failure: the failed page, a reload from the first page, or every page shown.
    func retry(_ api: APIClient, _ query: WorkspaceQuery, owner: WorkspaceOwner?, access: String? = nil) async {
        if restartNeeded { return await fetch(api, query, owner: owner, access: access) }
        if failedMore { return await fetch(api, query, more: true, owner: owner, access: access) }
        await refresh(api, query, owner: owner, access: access)
    }

    /// The banner line for the current issue, or nil when there is none.
    var issueLine: String? {
        guard let issue else { return nil }
        if restartNeeded {
            return issue == WorkspaceQuery.repeatedCursor.message
                ? "The list repeated a page, so it stopped here. Reload it from the top to continue." : issue
        }
        if failedMore { return "Couldn't load more. The results above are still current." }
        return isStale ? "Couldn't refresh. Showing the last results loaded." : issue
    }

    private static func bound(_ scope: ReadScope, _ read: () async throws -> WorkspacePage) async throws -> WorkspacePage {
        try await WorkspaceContext.$identity.withValue(scope.identity) {
            guard let owner = scope.owner else { return try await read() }
            return try await WorkspaceContext.$owner.withValue(owner) { try await read() }
        }
    }
}

/// One follow-up read at a time for a list screen: a newer read, or leaving the screen, cancels the last.
@MainActor
final class WorkspaceRereader {
    private var task: Task<Void, Never>?

    func run(_ read: @escaping @MainActor () async -> Void) {
        task?.cancel()
        task = Task { await read() }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    /// Runs `read` in the slot and returns once it, or whichever read replaced it meanwhile, has finished.
    func pull(_ read: @escaping @MainActor () async -> Void) async {
        run(read)
        while let current = task {
            await current.value
            if task == current { break }
        }
    }
}

/// A detail screen's one record: its content and presence follow only a current read that returned exactly it.
struct WorkspaceRecord {
    let noun: String
    /// The presence resource (`deal:<id>`), or nil when this member may not share one.
    let presence: String?
    let action: String
    let matches: (WorkspacePage) -> Bool

    init(_ noun: String, presence: String?, action: String = "viewing", matches: @escaping (WorkspacePage) -> Bool) {
        self.noun = noun
        self.presence = presence
        self.action = action
        self.matches = matches
    }

    /// The record is the page's root.
    static func root(_ noun: String, id: String, presence: String?, action: String = "viewing",
                     valid: @escaping (WorkspaceDocument) -> Bool = { _ in true }) -> Self {
        .init(noun, presence: presence, action: action) { same($0.root, id) && valid($0.root) }
    }

    /// The record is the object under `key` in the page's root.
    static func nested(_ noun: String, key: String, id: String, presence: String?, action: String = "viewing",
                       valid: @escaping (WorkspaceDocument) -> Bool = { _ in true }) -> Self {
        .init(noun, presence: presence, action: action) { page in
            guard case .object(let record) = page.root[key] else { return false }
            return same(record, id) && valid(record)
        }
    }

    static func same(_ record: WorkspaceDocument, _ id: String) -> Bool {
        !id.isEmpty && record.recordID.lowercased() == id.lowercased()
    }
}

/// Shares a verified record's presence for the whole screen; a screen without a record claims nothing.
private struct WorkspaceRecordPresence: ViewModifier {
    let record: WorkspaceRecord?
    let verified: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if let record {
            content.presenceResource(verified ? record.presence : nil, action: record.action)
        } else {
            content
        }
    }
}

/// A paged workspace list whose `header` stays visible while loading, empty or failed.
struct WorkspaceScreen<Header: View, Content: View>: View {
    @Environment(AppEnvironment.self) private var env
    @State private var load = WorkspaceLoad()
    @State private var rereader = WorkspaceRereader()
    /// A realtime refresh that arrived while a read was running; it runs once that read ends.
    @State private var deferredPulse = false
    let title: String
    let query: WorkspaceQuery
    let header: Header
    let content: (WorkspacePage, WorkspaceLoad) -> Content
    /// When set, `content` runs only for a current read of exactly this record.
    let record: WorkspaceRecord?

    init(_ title: String, _ query: WorkspaceQuery, record: WorkspaceRecord? = nil, @ViewBuilder header: () -> Header,
         @ViewBuilder content: @escaping (WorkspacePage, WorkspaceLoad) -> Content) {
        self.title = title
        self.query = query
        self.record = record
        self.header = header()
        self.content = content
    }

    /// Whether `page` is the current query's read, for this member and access, of exactly the screen's record.
    private func verified(_ page: WorkspacePage, owner: WorkspaceOwner?, access: String) -> Bool {
        guard let record else { return false }
        return load.loadedQuery == query && load.shows(owner, access: access) && record.matches(page)
    }

    private struct Key: Equatable {
        let query: WorkspaceQuery
        let revision: Int
        let owner: WorkspaceOwner?
        /// A role, restriction or client-preview change reads the list again under the new access.
        let access: String
    }

    var body: some View {
        let owner = env.session.workspaceOwner
        let access = env.session.shellIdentity
        List {
            header
            if let message = load.issueLine {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                    Button(load.restartNeeded ? "Reload from the top" : "Try again") {
                        reread { await load.retry(env.api, query, owner: owner, access: access) }
                    }
                    .disabled(load.loading)
                }
            }
            // Rows read for another member, workspace or access are hidden until this one's load replaces them.
            if let page = load.page, load.shows(owner, access: access), record == nil || load.loadedQuery == query {
                if let record, !verified(page, owner: owner, access: access) {
                    Section {
                        Label("This \(record.noun) couldn't be shown. The server answered with a different or incomplete \(record.noun).",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(WTheme.negative)
                        Button("Read it again") { load.reload() }
                            .disabled(load.loading)
                    }
                } else {
                    content(page, load)
                    if !page.next.isEmpty {
                        Button {
                            reread { await load.fetch(env.api, query, more: true, owner: owner, access: access) }
                        } label: {
                            if load.loading { ProgressView() } else { Text("Load more") }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .disabled(load.loading)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if load.page == nil || !load.shows(owner, access: access) || (record != nil && load.loadedQuery != query), load.issue == nil {
                ProgressView()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Key(query: query, revision: load.revision, owner: owner, access: access)) {
            await load.fetch(env.api, query, owner: owner, access: access)
        }
        .refreshable(action: pull(owner, access))
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in
            reread { await load.refresh(env.api, query, owner: env.session.workspaceOwner, access: env.session.shellIdentity) }
        }
        // A follow-up read started under the old member, workspace or access never lands under the new one.
        .onChange(of: owner) { rereader.cancel() }
        .onChange(of: access) { rereader.cancel() }
        .modifier(WorkspaceRealtimeRefresh(domains: RealtimeDomain.domains(forPath: query.path), refresh: refreshInPlace))
        .onChange(of: load.loading) { _, loading in
            guard !loading, deferredPulse else { return }
            deferredPulse = false
            refreshInPlace()
        }
        .modifier(WorkspaceRecordPresence(record: record, verified: load.page.map { verified($0, owner: owner, access: access) } ?? false))
        .onDisappear { rereader.cancel() }
    }

    /// Re-reads every page shown and swaps them in; a read already running finishes first instead of being cut short.
    private func refreshInPlace() {
        guard load.page != nil else { return }
        if load.loading {
            deferredPulse = true
            return
        }
        reread { await load.refresh(env.api, query, owner: env.session.workspaceOwner, access: env.session.shellIdentity) }
    }

    /// One follow-up read at a time; a newer one, or leaving the screen, stops the last.
    private func reread(_ read: @escaping @MainActor () async -> Void) {
        rereader.run(read)
    }

    /// The pull, built from sendable values only so it captures nothing generic.
    private func pull(_ owner: WorkspaceOwner?, _ access: String) -> @Sendable () async -> Void {
        let rereader = rereader, load = load, api = env.api, query = query
        return { @MainActor in await rereader.pull { await load.refresh(api, query, owner: owner, access: access) } }
    }
}

/// Refreshes a visible list on its realtime domain; a covered screen waits until shown again.
private struct WorkspaceRealtimeRefresh: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    let domains: Set<RealtimeDomain>
    let refresh: @MainActor () -> Void
    @State private var visible = false
    @State private var missed = false

    func body(content: Content) -> some View {
        content
            .onChange(of: env.realtime.pulse(forAny: domains)) {
                if visible { refresh() } else { missed = true }
            }
            .onAppear {
                visible = true
                guard missed else { return }
                missed = false
                refresh()
            }
            .onDisappear { visible = false }
    }
}

extension WorkspaceScreen where Header == EmptyView {
    init(_ title: String, _ query: WorkspaceQuery, record: WorkspaceRecord? = nil,
         @ViewBuilder content: @escaping (WorkspacePage, WorkspaceLoad) -> Content) {
        self.init(title, query, record: record, header: { EmptyView() }, content: content)
    }
}

extension String {
    /// Wraps after the @ and never adds a hyphen, which would read as part of the address.
    var unhyphenated: String { map { $0 == "@" ? "@\u{200B}" : "\($0)\u{2060}" }.joined() }
}

struct WorkspaceRow: View {
    let title: String
    var subtitle: String
    var symbol: String?
    var color: Color
    var value: String

    init(_ title: String, _ subtitle: String = "", symbol: String? = nil, color: Color = WTheme.accentDeep, value: String = "") {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.color = color
        self.value = value
    }

    var body: some View {
        HStack(spacing: 12) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(color)
                    .frame(width: 34, height: 34)
                    .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title.contains("@") ? title.unhyphenated : title).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                    .accessibilityLabel(title)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if !value.isEmpty {
                Spacer()
                Text(value).font(.subheadline.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct WorkspaceRows<Content: View>: View {
    let rows: [WorkspaceDocument]
    let empty: String
    let content: (WorkspaceDocument) -> Content

    init(_ rows: [WorkspaceDocument], empty: String, @ViewBuilder content: @escaping (WorkspaceDocument) -> Content) {
        self.rows = rows
        self.empty = empty
        self.content = content
    }

    /// Rows keyed by record id, falling back to position, so row state follows its record.
    private var keyed: [WorkspaceKeyedRow] { WorkspaceKeyedRow.key(rows) }

    var body: some View {
        if rows.isEmpty {
            Text(empty).foregroundStyle(.secondary)
        } else {
            ForEach(keyed) { item in content(item.row) }
        }
    }
}

extension EnvironmentValues {
    /// Set where an editor is the root of its own sheet, so it offers Cancel; a pushed one has Back.
    @Entry var editorInSheet = false
}

struct WorkspaceEditor<Content: View>: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorInSheet) private var inSheet
    @State private var action = WorkspaceAction()
    /// The save shown in the open confirmation, with where it was asked.
    @State private var asked: WorkspaceAsk<@MainActor () async throws -> Void>?
    /// Set once a save lands, so a late retry or a second tap never writes it again.
    @State private var saved = false
    let title: String
    let submit: String
    let valid: Bool
    let confirmation: String?
    let save: @MainActor () async throws -> Void
    let content: Content

    init(_ title: String, submit: String = "Save", valid: Bool = true, confirmation: String? = nil,
         save: @escaping @MainActor () async throws -> Void, @ViewBuilder content: () -> Content) {
        self.title = title
        self.submit = submit
        self.valid = valid
        self.confirmation = confirmation
        self.save = save
        self.content = content()
    }

    var body: some View {
        Form { content }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if inSheet {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(action.busy) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submit) {
                        if let confirmation {
                            asked = WorkspaceAsk(save, message: confirmation, session: env.session)
                        } else {
                            commit(save, in: env.session.currentOrgID)
                        }
                    }
                    .disabled(!valid || action.busy || saved)
                    .confirmationDialog(asked?.message ?? "", isPresented: Binding(
                        get: { asked != nil },
                        set: { if !$0 { asked = nil } }
                    ), titleVisibility: .visible, presenting: asked) { ask in
                        Button(submit) { confirm(ask) }
                        Button("Cancel", role: .cancel) {}
                    }
                }
            }
            .interactiveDismissDisabled(action.busy)
            .navigationBarBackButtonHidden(action.busy)
            .workspaceAction(action)
            .onChange(of: env.session.currentOrgID) { asked = nil }
            .onChange(of: env.session.user?.id) { asked = nil }
            // An open editor holds back a rebuild of a restricted member's shell until it closes.
            .onAppear { WorkspaceActivity.shared.editorOpened() }
            .onDisappear { WorkspaceActivity.shared.editorClosed() }
    }

    /// A confirmation answered late is checked again: same member and workspace, the same summary it showed, still valid.
    private func confirm(_ ask: WorkspaceAsk<@MainActor () async throws -> Void>) {
        asked = nil
        guard ask.current(env.session) else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        guard ask.message == confirmation, valid else {
            action.error = "The details changed after you were asked, so nothing was saved. Review them and save again."
            return
        }
        commit(ask.value, in: ask.org)
    }

    private func commit(_ save: @escaping @MainActor () async throws -> Void, in org: String?) {
        guard !saved, valid, !action.busy else { return }
        action.run({
            guard !saved else { return }
            try await save()
            saved = true
            dismiss()
        }, in: org)
    }
}

/// A row identified by its record id, or its position when missing or repeated.
struct WorkspaceKeyedRow: Identifiable {
    let id: String
    let index: Int
    let row: WorkspaceDocument

    static func key(_ rows: [WorkspaceDocument]) -> [WorkspaceKeyedRow] {
        var seen = Set<String>()
        return rows.enumerated().map { index, row in
            let recordID = row.recordID
            let key = !recordID.isEmpty && seen.insert(recordID).inserted ? "id:" + recordID : "#\(index)"
            return WorkspaceKeyedRow(id: key, index: index, row: row)
        }
    }
}

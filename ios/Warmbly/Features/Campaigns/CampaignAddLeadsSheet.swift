import SwiftUI

/// Adds existing contacts as leads like the dashboard's "Add from contacts": current leads locked, one PATCH /contacts `add_campaigns` sent as confirmed.
struct CampaignAddLeadsSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let campaignID: String
    let campaignName: String
    /// Fired after a successful add so the leads list can reload.
    let onAdded: () async -> Void

    private static let pageSize = 100

    /// The search a select-all was made on, fixed so a later edit to the search can't widen it.
    private struct Frozen {
        let body: ContactSearchBody
        let key: Data
        let total: Int
    }

    /// What the member confirmed, with the exact request it sends.
    private struct Plan {
        let body: ContactBulkEditBody
        let phrase: String
        let allMatching: Bool
        let excluded: Int
        let skipActive: Bool
        /// Who, where and with which access it was reviewed.
        let owner: WorkspaceOwner
        let access: String
    }

    // Search
    @State private var query = ""
    @State private var labelIDs: Set<String> = []
    @State private var labels = ContactCategoryStore()

    // Rows on screen and the search they answer
    @State private var rows: [Contact] = []
    @State private var loadedKey: Data?
    @State private var total: Int?
    @State private var cursor: String?
    @State private var hasMore = false
    @State private var followed: Set<String> = []
    @State private var loading = false
    @State private var loadingMore = false
    @State private var everLoaded = false
    @State private var issue: String?
    @State private var staleIssue: String?
    @State private var moreIssue: String?
    @State private var accessLost = false
    @State private var generation = 0

    // Selection
    @State private var picked: Set<String> = []
    @State private var frozen: Frozen?
    @State private var excluded: Set<String> = []
    @State private var skipActive = false
    @State private var capNotice: String?

    // Sending
    @State private var opened: WorkspaceAsk<Void>?
    @State private var action = WorkspaceAction()
    @State private var asked: WorkspaceAsk<Plan>?
    /// The reviewed add; while its outcome is uncertain only it may be sent again, with its key.
    @State private var send = ContactBulkSendState()
    @State private var refusal: String?
    @State private var confirmDiscard = false
    @State private var finished = false
    /// Adding someone who isn't a contact yet, straight into this campaign.
    @State private var creating = false
    @State private var createStore = ContactsStore()

    private var access: ContactBulkAccess { ContactBulkAccess(session: env.session) }
    private var allMatching: Bool { frozen != nil }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Add leads")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { requestClose() }
                    }
                    if canCreate {
                        ToolbarItem(placement: .primaryAction) {
                            Button { creating = true } label: {
                                Label("New contact", systemImage: "person.badge.plus")
                            }
                            .disabled(action.busy)
                            .accessibilityHint("Adds someone who isn't a contact yet as a lead of \(campaignName)")
                        }
                    }
                    // Sheet sources write contacts across the workspace, so only an unrestricted contact manager sees them.
                    if SheetSyncAccess(session: env.session).write {
                        ToolbarItem(placement: .primaryAction) {
                            NavigationLink {
                                LeadSourcesView(campaign: SheetSyncCampaign(id: campaignID, name: campaignName))
                            } label: {
                                Label("Google Sheets", systemImage: "tablecells")
                            }
                        }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if canUseList, selectedCount > 0 { addBar }
                }
        }
        .interactiveDismissDisabled(selectedCount > 0 || action.busy)
        .workspaceAction(action)
        .fullScreenCover(isPresented: $creating) {
            ContactAddFlow(store: createStore, categoryStore: labels,
                           context: .campaign(id: campaignID, name: campaignName)) { _ in
                // The leads list and this picker refresh; the member stays here.
                Task {
                    await onAdded()
                    await load()
                }
            }
        }
        .confirmationDialog(asked.map { "Add \($0.value.phrase) to \(campaignName)?" } ?? "",
                            isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                            titleVisibility: .visible, presenting: asked) { ask in
            Button("Add to \(campaignName)") { confirm(ask) }
            Button("Cancel", role: .cancel) {}
        } message: { ask in
            Text(confirmMessage(ask.value))
        }
        .confirmationDialog("Discard your selection?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard selection", role: .destructive) { dismiss() }
            Button("Keep choosing", role: .cancel) {}
        } message: {
            Text(send.uncertain
                 ? "An earlier add may already have applied. Check the leads of \(campaignName) before adding these people again."
                 : "No one has been added to \(campaignName) yet.")
        }
        .alert("Couldn't add leads", isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(refusal ?? "") }
        .task {
            if opened == nil { opened = WorkspaceAsk((), message: "", session: env.session) }
            await send.capture(env.session)
            if access.read { await labels.load(env.api) }
        }
        .task(id: currentKey) {
            guard canUseList else { return }
            if everLoaded {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            await load()
        }
        .onChange(of: currentKey) { clearSelection() }
        .onChange(of: env.session.currentOrgID) { checkScope() }
        .onChange(of: env.session.user?.id) { checkScope() }
        .onChange(of: env.session.shellIdentity) { checkScope() }
    }

    private var canUseList: Bool { access.read && access.write && !accessLost }

    /// Creating one contact into this campaign: the same gate the add flow checks again at the write.
    private var canCreate: Bool {
        !accessLost && ContactAddContext.campaign(id: campaignID, name: campaignName).allowed(env.session)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if !access.read || accessLost {
            ContentUnavailableView("Can't list contacts", systemImage: "lock",
                                   description: Text("Your role no longer allows reading the workspace's contacts, so nothing can be picked here."))
        } else if !access.write {
            ContentUnavailableView("Needs Manage contacts", systemImage: "lock",
                                   description: Text("Adding contacts to a campaign needs a role that can manage contacts across the whole workspace."))
        } else {
            list
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search name, email, company")
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    @ViewBuilder
    private var list: some View {
        if rows.isEmpty, issue == nil, loading || !everLoaded {
            ScrollView { SkeletonRows(rows: 8) }
        } else if let issue, rows.isEmpty {
            ErrorStateView(title: "Couldn't load contacts", message: issue) { await load() }
        } else {
            List {
                controls
                if rows.isEmpty, showsCurrent {
                    Section {
                        EmptyStateView(
                            title: filtered ? "No contacts match" : "No contacts yet",
                            message: filtered ? "Try a different search or label." : "Import a file or add contacts first."
                        )
                        .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        ForEach(rows) { contact in row(contact) }
                        pagingRow
                    } footer: {
                        if showsCurrent, let total {
                            Text("\(rows.count.formatted()) of \(total.formatted()) shown")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await load() }
        }
    }

    private var filtered: Bool { !trimmedQuery.isEmpty || !labelIDs.isEmpty }

    @ViewBuilder
    private var controls: some View {
        Section {
            labelMenu
            if let staleIssue {
                VStack(alignment: .leading, spacing: 6) {
                    Label(staleIssue, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
                    Button("Try again") { Task { await load() } }.frame(minHeight: 44)
                }
            }
            if let failure = send.failure, send.uncertain {
                VStack(alignment: .leading, spacing: 6) {
                    Label(failure.message, systemImage: "questionmark.circle").font(.footnote).foregroundStyle(WTheme.warning)
                    ContactBulkUncertainActions(send: send, what: "who is already in \(campaignName)",
                                                check: { Task { await check() } },
                                                resend: { if let intent = send.again() { run(intent) } })
                }
            }
            if let capNotice {
                Label(capNotice, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
            }
            selectionControls
        } footer: {
            Text(allMatching
                 ? "Every contact matching this search when you add, minus the ones you untick. People already in \(campaignName) stay as they are."
                 : "People already in \(campaignName) are shown but can't be picked.")
        }
    }

    private var labelMenu: some View {
        Menu {
            ForEach(labels.categories) { label in
                Toggle(label.title ?? "Untitled", isOn: Binding(
                    get: { labelIDs.contains(label.id) },
                    set: { on in if on { labelIDs.insert(label.id) } else { labelIDs.remove(label.id) } }
                ))
            }
            if !labelIDs.isEmpty {
                Divider()
                Button("Any label", systemImage: "xmark") { labelIDs.removeAll() }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "tag").foregroundStyle(WTheme.inkSecondary).frame(width: 20)
                Text("Labels").foregroundStyle(WTheme.ink)
                Spacer(minLength: 8)
                Text(labelSummary).foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(labels.categories.isEmpty)
        .accessibilityLabel("Filter by label, \(labelSummary)")
    }

    private var labelSummary: String {
        if labels.categories.isEmpty { return labels.isLoading ? "Loading…" : "No labels" }
        guard !labelIDs.isEmpty else { return "Any" }
        let names = labels.categories.filter { labelIDs.contains($0.id) }.map { $0.title ?? "Untitled" }
        return names.count <= 2 ? names.joined(separator: ", ") : "\(names.count) labels"
    }

    private var selectionControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { selectionButtons }
            VStack(alignment: .leading, spacing: 4) { selectionButtons }
        }
        .buttonStyle(.borderless)
        .disabled(!showsCurrent || action.busy)
    }

    @ViewBuilder
    private var selectionButtons: some View {
        if !allMatching {
            Button(allLoadedPicked ? "Clear loaded" : "Select loaded (\(selectableLoaded.count.formatted()))") { toggleLoaded() }
                .frame(minHeight: 44)
                .disabled(selectableLoaded.isEmpty)
        }
        if canSelectAllMatching, let total {
            Button("Select all \(total.formatted()) matching") { selectAllMatching() }
                .frame(minHeight: 44)
        } else if !allMatching, let total, total > ContactActionTarget.maxAllMatching, hasMore {
            Text("Over \(ContactActionTarget.maxAllMatching.formatted()) match. Narrow the search to add them all.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if selectedCount > 0 {
            Button("Clear", role: .destructive) { clearSelection() }
                .frame(minHeight: 44)
        }
        if loading || !showsCurrent {
            ProgressView().controlSize(.small)
        }
    }

    private func row(_ contact: Contact) -> some View {
        let already = enrolled(contact)
        let on = !already && isPicked(contact.id)
        return Button {
            toggle(contact)
        } label: {
            HStack(spacing: 12) {
                if already {
                    Image(systemName: "lock.fill").font(.system(size: 14)).foregroundStyle(.tertiary).frame(width: 22, height: 22)
                } else {
                    ContactCheckCircle(on: on, size: 22)
                }
                WAvatar(name: contact.displayName, seed: contact.id, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(contact.displayName).font(.body.weight(.medium)).lineLimit(1)
                        if let company = contact.company, !company.isEmpty {
                            Text(company).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    if contact.hasName, let email = contact.email, !email.isEmpty {
                        Text(email).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                    let tags = (contact.categories ?? []).prefix(3).compactMap(\.title)
                    if !tags.isEmpty {
                        Text(tags.joined(separator: " · ")).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if already {
                    Text("In campaign").font(.caption2.weight(.medium)).foregroundStyle(WTheme.positive)
                }
            }
            .frame(minHeight: 48)
            .contentShape(Rectangle())
            .opacity(already ? 0.55 : (showsCurrent ? 1 : 0.5))
        }
        .buttonStyle(.plain)
        .disabled(already || !showsCurrent || action.busy)
        .accessibilityLabel(rowAccessibility(contact, already: already, on: on))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func rowAccessibility(_ contact: Contact, already: Bool, on: Bool) -> String {
        var parts = [contact.displayName]
        if let email = contact.email, contact.hasName, !email.isEmpty { parts.append(email) }
        parts.append(already ? "already in \(campaignName)" : (on ? "selected" : "not selected"))
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var pagingRow: some View {
        if let moreIssue {
            VStack(alignment: .leading, spacing: 6) {
                Text(moreIssue).font(.footnote).foregroundStyle(WTheme.warning)
                if hasMore {
                    Button("Load more") {
                        self.moreIssue = nil
                        Task { await loadMore() }
                    }
                    .frame(minHeight: 44)
                }
            }
        } else if hasMore, showsCurrent {
            HStack {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
            .frame(minHeight: 44)
            .listRowSeparator(.hidden)
            .onAppear { Task { await loadMore() } }
        }
    }

    // MARK: Add bar

    private var addBar: some View {
        VStack(spacing: 8) {
            Toggle(isOn: $skipActive) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Skip people another campaign is emailing").font(.subheadline)
                    Text("Leaves out anyone pending, active or paused in another live campaign.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 44)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(selectionPhrase).font(.subheadline.weight(.semibold)).monospacedDigit()
                    if allMatching {
                        Text(excluded.isEmpty ? "Every match of this search" : "Every match minus \(excluded.count.formatted()) unticked")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    ask()
                } label: {
                    Group {
                        if action.busy || send.busy {
                            ProgressView().tint(.white)
                        } else {
                            Text("Add to campaign").font(.subheadline.weight(.semibold))
                        }
                    }
                    .padding(.horizontal, 18)
                    .frame(minHeight: 48)
                    .background(WTheme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .foregroundStyle(.white)
                }
                .buttonStyle(TapScaleStyle())
                // While an earlier add may have applied, only its explicit resend or a confirmed new request goes on.
                .disabled(action.busy || send.busy || send.uncertain || finished || !showsCurrent)
                .accessibilityHint("Asks before adding \(selectionPhrase) to \(campaignName)")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
    }

    // MARK: Selection

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func searchBody() -> ContactSearchBody {
        ContactSearchBody(query: trimmedQuery.isEmpty ? nil : trimmedQuery,
                          categoryIDs: labelIDs.isEmpty ? nil : labelIDs.sorted())
    }

    private static func key(_ body: ContactSearchBody) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(body)
    }

    private var currentKey: Data? { Self.key(searchBody()) }

    /// The rows and total on screen answer the search as it stands now.
    private var showsCurrent: Bool { loadedKey != nil && loadedKey == currentKey }

    private func enrolled(_ contact: Contact) -> Bool {
        contact.campaigns?.contains { $0.id == campaignID } ?? false
    }

    private var selectableLoaded: [String] { rows.filter { !enrolled($0) }.map(\.id) }

    private var allLoadedPicked: Bool {
        let ids = selectableLoaded
        return !ids.isEmpty && ids.allSatisfy { picked.contains($0) }
    }

    private func isPicked(_ id: String) -> Bool { allMatching ? !excluded.contains(id) : picked.contains(id) }

    private var selectedCount: Int {
        if let frozen { return max(0, frozen.total - excluded.count) }
        return picked.count
    }

    private var selectionPhrase: String {
        let n = selectedCount
        return "\(allMatching ? "About " : "")\(n.formatted()) contact\(n == 1 ? "" : "s")"
    }

    private var canSelectAllMatching: Bool {
        guard !allMatching, showsCurrent, let total, total > 0, total <= ContactActionTarget.maxAllMatching else { return false }
        return hasMore || total > rows.count
    }

    private func toggle(_ contact: Contact) {
        guard showsCurrent, !enrolled(contact) else { return }
        capNotice = nil
        if allMatching {
            if excluded.contains(contact.id) { excluded.remove(contact.id) } else { excluded.insert(contact.id) }
        } else if picked.contains(contact.id) {
            picked.remove(contact.id)
        } else if picked.count >= ContactActionTarget.maxListed {
            capNotice = "Pick up to \(ContactActionTarget.maxListed.formatted()) contacts at a time, or select every match of the search."
        } else {
            picked.insert(contact.id)
        }
    }

    private func toggleLoaded() {
        guard showsCurrent, !allMatching else { return }
        capNotice = nil
        let ids = selectableLoaded
        if allLoadedPicked {
            picked.subtract(ids)
            return
        }
        for id in ids where !picked.contains(id) {
            guard picked.count < ContactActionTarget.maxListed else {
                capNotice = "Picked the first \(ContactActionTarget.maxListed.formatted()). Select every match of the search to add more."
                break
            }
            picked.insert(id)
        }
    }

    private func selectAllMatching() {
        guard canSelectAllMatching, let total, let key = currentKey else { return }
        capNotice = nil
        picked.removeAll()
        // People already in the campaign that are on screen stay out of the request.
        excluded = Set(rows.filter(enrolled).map(\.id))
        frozen = Frozen(body: searchBody(), key: key, total: total)
    }

    private func clearSelection() {
        picked.removeAll()
        excluded.removeAll()
        frozen = nil
        capNotice = nil
        asked = nil
    }

    // MARK: Loading

    private func load() async {
        guard canUseList else { return }
        generation += 1
        let gen = generation
        let body = searchBody()
        let key = Self.key(body)
        let owner = env.session.workspaceOwner
        loading = true
        defer { if gen == generation { loading = false } }
        do {
            let page: ContactSearchPage = try await env.api.post("contacts/search", body: body, query: ["limit": "\(Self.pageSize)"])
            guard gen == generation, owner == env.session.workspaceOwner else { return }
            rows = page.data
            total = (page.pagination?.total).map(Int.init)
            let next = page.pagination?.nextCursor ?? ""
            cursor = next.isEmpty ? nil : next
            hasMore = page.pagination?.hasMore == true && !next.isEmpty
            followed = next.isEmpty ? [] : [next]
            loadedKey = key
            everLoaded = true
            issue = nil
            staleIssue = nil
            moreIssue = nil
            if let frozen, frozen.key == key {
                excluded.formUnion(rows.filter(enrolled).map(\.id))
            }
        } catch is CancellationError {
            return
        } catch {
            guard gen == generation, owner == env.session.workspaceOwner else { return }
            everLoaded = true
            if ContactsStore.lostAccess(error) {
                dropRows()
                clearSelection()
                accessLost = true
            } else if loadedKey != nil, loadedKey == key, !rows.isEmpty {
                staleIssue = "Couldn't refresh this list. What's shown may be out of date. \(error.localizedDescription)"
            } else {
                dropRows()
                issue = error.localizedDescription
            }
        }
    }

    private func loadMore() async {
        guard canUseList, !loadingMore, moreIssue == nil, hasMore, let current = cursor, showsCurrent else { return }
        let gen = generation
        let key = loadedKey
        let owner = env.session.workspaceOwner
        loadingMore = true
        defer { loadingMore = false }
        do {
            let page: ContactSearchPage = try await env.api.post(
                "contacts/search", body: searchBody(), query: ["limit": "\(Self.pageSize)", "cursor": current]
            )
            guard gen == generation, key == loadedKey, owner == env.session.workspaceOwner else { return }
            let known = Set(rows.map(\.id))
            let fresh = page.data.filter { !known.contains($0.id) }
            rows.append(contentsOf: fresh)
            if let frozen, frozen.key == key {
                excluded.formUnion(fresh.filter(enrolled).map(\.id))
            }
            if let total = page.pagination?.total { self.total = Int(total) }
            let next = page.pagination?.nextCursor ?? ""
            guard page.pagination?.hasMore == true, !next.isEmpty else {
                hasMore = false
                cursor = nil
                return
            }
            guard followed.insert(next).inserted, !fresh.isEmpty || page.data.isEmpty else {
                hasMore = false
                cursor = nil
                moreIssue = "Warmbly kept returning the same contacts, so the list stopped here. Pull to refresh to start again."
                return
            }
            cursor = next
        } catch is CancellationError {
            return
        } catch {
            guard gen == generation, key == loadedKey, owner == env.session.workspaceOwner else { return }
            if ContactsStore.lostAccess(error) {
                dropRows()
                clearSelection()
                accessLost = true
            } else {
                moreIssue = "Couldn't load more contacts. \(error.localizedDescription)"
            }
        }
    }

    private func dropRows() {
        rows = []
        loadedKey = nil
        total = nil
        cursor = nil
        hasMore = false
        followed = []
        staleIssue = nil
        moreIssue = nil
    }

    // MARK: Adding

    private func requestClose() {
        guard !action.busy else { return }
        if selectedCount > 0 { confirmDiscard = true } else { dismiss() }
    }

    /// The request for the current selection, or nil with the reason it can't be sent.
    private func plan() -> Plan? {
        guard showsCurrent else { return nil }
        var body: ContactBulkEditBody
        if let frozen {
            guard frozen.total <= ContactActionTarget.maxAllMatching else {
                refusal = "That search matches more than \(ContactActionTarget.maxAllMatching.formatted()) contacts. Narrow it and try again."
                return nil
            }
            guard frozen.key == currentKey, selectedCount > 0 else { return nil }
            body = ContactBulkEditBody(contacts: [], all: true, filters: frozen.body,
                                       exclude: excluded.isEmpty ? nil : excluded.sorted())
        } else {
            guard !picked.isEmpty else { return nil }
            guard picked.count <= ContactActionTarget.maxListed else {
                refusal = "Pick up to \(ContactActionTarget.maxListed.formatted()) contacts at a time, or select every match of the search."
                return nil
            }
            body = ContactBulkEditBody(contacts: picked.sorted())
        }
        body.addCampaigns = [campaignID]
        if skipActive { body.skipActiveInOtherCampaigns = true }
        guard let owner = env.session.workspaceOwner, !env.session.isSwitchingOrganization else { return nil }
        let n = selectedCount
        return Plan(body: body, phrase: "\(allMatching ? "about " : "")\(n.formatted()) contact\(n == 1 ? "" : "s")",
                    allMatching: allMatching, excluded: excluded.count, skipActive: skipActive,
                    owner: owner, access: env.session.shellIdentity)
    }

    private func ask() {
        guard !action.busy, !send.busy, !send.uncertain, !finished, let plan = plan() else { return }
        asked = WorkspaceAsk(plan, message: "", session: env.session)
    }

    private func confirmMessage(_ plan: Plan) -> String {
        var parts: [String] = []
        parts.append("They become leads of \(campaignName). If it's running, it starts emailing them on its schedule; unsubscribed and suppressed contacts are never emailed.")
        parts.append("People already in it stay as they are.")
        if plan.allMatching {
            let minus = plan.excluded > 0 ? ", minus \(plan.excluded.formatted()) left out" : ""
            parts.append("This adds every contact matching the search when it runs\(minus). The count is an estimate and can change if contacts change.")
        } else {
            parts.append("Only the contacts you ticked are added.")
        }
        if plan.skipActive {
            parts.append("Anyone pending, active or paused in another live campaign is skipped, so fewer may be added.")
        }
        return parts.joined(separator: " ")
    }

    private func confirm(_ ask: WorkspaceAsk<Plan>) {
        asked = nil
        guard ask.current(env.session), let opened, opened.current(env.session),
              env.session.workspaceOwner == ask.value.owner, env.session.shellIdentity == ask.value.access else {
            refusal = WorkspaceAsk<Void>.outdated
            return
        }
        // The selection or options changed while the question was open: ask again rather than send something unreviewed.
        guard let now = plan(), ContactBulkIntent.encoded(now.body) == ContactBulkIntent.encoded(ask.value.body) else {
            refusal = "The selection changed after you were asked, so nothing was added. Review it and try again."
            return
        }
        guard let intent = send.prepare(ask.value.body, owner: ask.value.owner, access: ask.value.access) else {
            settle()
            return
        }
        run(intent)
    }

    /// Shows a settled refusal as an alert; an uncertain outcome stays in the list with its actions.
    private func settle() {
        guard !send.uncertain, let failure = send.failure else { return }
        refusal = failure.message
        var moved = false
        if case .moved = failure { moved = true }
        send.clearSettled()
        if moved { checkScope() }
    }

    /// Refreshes the leads behind and this list, so the member can see who was added before doing anything else.
    private func check() async {
        await onAdded()
        await load()
    }

    /// Sends `intent` with its key; a fresh-sign-in retry runs this same closure again.
    private func run(_ intent: ContactBulkIntent) {
        guard !action.busy, !send.busy, !finished else { return }
        let session = env.session, state = send, name = campaignName
        let lostText = "Warmbly didn't confirm the add to \(name), so some or all of these people may already be leads. Check its leads, then send the same request again to ask Warmbly how it ended."
        action.run({
            guard let attempt = state.begin(intent) else { return }
            do {
                // A 2xx is accepted whether it carries rows or nothing; the rows never say how many were added.
                _ = try await intent.send(session)
            } catch let error as APIError where error.code == "reauth_required" {
                state.paused(attempt)
                throw error
            } catch {
                state.fail(error, lostText: lostText, attempt: attempt)
                guard !Task.isCancelled else { return }
                settle()
                return
            }
            guard state.succeeded(attempt), !Task.isCancelled else { return }
            finished = true
            await onAdded()
            dismiss()
        }, in: intent.owner.orgID)
    }

    /// The workspace, member or role changed: nothing from the old scope stays selectable or sendable.
    private func checkScope() {
        guard let opened, !opened.current(env.session), !finished else { return }
        clearSelection()
        dropRows()
        // An uncertain add stays on record; the sign-in read is redone for the new scope.
        send.rescope()
        skipActive = false
        labelIDs.removeAll()
        issue = nil
        accessLost = false
        everLoaded = false
        self.opened = WorkspaceAsk((), message: "", session: env.session)
        Task {
            await send.capture(env.session)
            if access.read { await labels.load(env.api) }
            await load()
        }
    }
}

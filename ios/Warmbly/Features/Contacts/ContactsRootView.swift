import SwiftUI

/// Contacts tab root, matching the campaigns/unibox browser: a compact
/// search-pill header with a hamburger that slides in the navigation drawer
/// (browse scopes + categories with counts), a dense full-width hairline list,
/// and server-side filtering so every scope has correct totals and infinite
/// scroll. Full control: advanced criteria filters, multi-select bulk edit and
/// delete, a stepped onboarding add flow, and rich individual editing.
struct ContactsRootView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var store = ContactsStore()
    @State private var categoryStore = ContactCategoryStore()
    /// The page's one Advisor read for its summary line.
    @State private var advisor = AdvisorSurfaceFindings()
    @State private var advisorRevision = 0
    @State private var path: [Contact] = []
    @State private var sidebarOpen = false
    /// What the detail column shows when the list and detail sit side by side.
    @State private var openContact: Contact?
    @State private var layout = SplitMetrics.stacked
    @State private var showCreate = false
    @State private var showFilters = false
    /// The selection the bulk edit sheet was opened over.
    @State private var bulkEditTarget: ContactActionTarget?
    /// The selection a research batch was opened over, frozen with its filters and count.
    @State private var researchTarget: ContactActionTarget?
    /// A bulk action waiting on its confirmation, over the selection frozen when it was asked.
    @State private var pendingBulk: PendingBulk?
    /// One bulk action at a time, so a repeated tap cannot send a second one.
    @State private var bulkBusy = false
    /// The keyed subscribe or unsubscribe; while its outcome is uncertain only it may be sent again.
    @State private var subscription = ContactBulkSendState()
    /// What that request was confirmed over, for an explicit resend.
    @State private var subscriptionAsked: PendingBulk?
    @State private var pendingDelete: Contact?
    /// A single contact about to be marked subscribed again, waiting on its confirmation.
    @State private var pendingResubscribe: Contact?
    @State private var editing: Contact?
    @State private var actionError: String?
    @State private var rowsShown = false
    @State private var tool: ContactsTool?
    /// The workspace whose saved view is applied.
    @State private var viewOrg: String?
    @State private var notice: String?
    /// A shared selection action (verify, verdicts, segment, CRM push) open over its frozen selection.
    @State private var selectionSheet: ContactSelectionSheetItem?
    /// Segments and campaigns the filter sheet and its chips can name.
    @State private var criteriaOptions = ContactCriteriaOptions()
    /// An export of the list, frozen when it was asked for.
    @State private var exportGrant: ContactExportGrant?

    private struct PendingBulk: Identifiable {
        enum Kind { case delete, subscribe, unsubscribe }
        let kind: Kind
        let target: ContactActionTarget
        /// The member's roles and scope when asked.
        let access: String
        var id: UUID { target.id }
    }
    @FocusState private var searchFocused: Bool

    private static let sidebarWidth: CGFloat = 300

    /// Writes need Manage contacts in a workspace its reseller has not paused; reads stay as they are.
    private var canManage: Bool { ContactAccess.canManage(env.session) }
    /// Starting enrichment spends Apollo credits and writes contacts, so it takes both gates.
    private var canEnrich: Bool { ApolloEnrichStartView.allowed(env.session) }
    private var pulseKey: Int { env.realtime.pulse(for: .contacts) }

    /// The member's contact categories (session), in position order.
    private var drawerCategories: [ContactCategory] { categoryStore.categories }

    var body: some View {
        withSelectionEffects
    }

    // Keep each modifier chain short enough for Swift to type-check independently.
    private var shell: some View {
        ListDetailShell(
            path: $path,
            openItem: $openContact,
            sidebarOpen: $sidebarOpen,
            layout: $layout,
            sidebarWidth: Self.sidebarWidth,
            drawerRadius: 22,
            dimOpacity: 0.22,
            placeholder: DetailPlaceholder(
                title: "No contact open",
                message: "Pick a contact to see their journey, notes and campaigns here.",
                symbol: "person.2"
            )
        ) {
            mainPane
                .toolbar(.hidden, for: .navigationBar)
                .tabBarHidden(sidebarOpen || store.selectionMode)
                .navigationDestination(for: Contact.self) { contact in
                    detail(contact)
                }
        } drawer: { topInset, revealed in
            sidebar(topInset: topInset, revealed: revealed)
        } detail: { contact in
            detail(contact)
        }
    }

    private var withCreationSheets: some View {
        shell
            .fullScreenCover(isPresented: $showCreate) {
                ContactAddFlow(store: store, categoryStore: categoryStore) { created in
                    if let first = created.first { open(first) }
                }
            }
            .sheet(isPresented: $showFilters) {
                ContactFiltersSheet(
                    categories: categoryStore.categories,
                    initial: store.filters,
                    customFieldKeys: store.customFieldKeys,
                    options: criteriaOptions
                ) { store.applyFilters($0, campaignsAllowed: canPickCampaigns) }
                .presentationDetents([.large])
                .task {
                    await criteriaOptions.load(env.api, org: env.session.currentOrgID, segments: true, campaigns: canPickCampaigns)
                }
            }
            .onChange(of: canPickCampaigns) { _, allowed in
                // A member who lost the campaigns role keeps no campaign criteria they can no longer read.
                if !allowed { store.applyFilters(store.filters, campaignsAllowed: false) }
            }
    }

    private var withEditSheets: some View {
        withCreationSheets
            .sheet(item: $bulkEditTarget) { target in
                ContactBulkEditSheet(
                    ids: target.selection.contacts,
                    categories: categoryStore.categories,
                    campaigns: canPickCampaigns ? store.campaignOptions : [],
                    loadCampaigns: { if canPickCampaigns { await store.loadCampaignOptions(env.api) } },
                    selection: target.allMatching ? target.selection : nil,
                    count: target.count,
                    onApplied: {
                        // The sheet sent its own keyed request; the selection is cleared only after it succeeded.
                        guard env.session.workspaceOwner == target.owner else { return }
                        store.exitSelection()
                        await store.load(env.api)
                    }
                )
            }
            .sheet(item: $editing) { contact in
                ContactBulkEditSheet(
                    ids: [contact.id],
                    categories: categoryStore.categories,
                    campaigns: canPickCampaigns ? store.campaignOptions : [],
                    loadCampaigns: { if canPickCampaigns { await store.loadCampaignOptions(env.api) } },
                    count: 1,
                    onApplied: { await store.load(env.api) }
                )
            }
            .sheet(item: $researchTarget) { target in
                ContactBatchResearchSheet(target: target) {
                    guard env.session.workspaceOwner == target.owner else { return }
                    store.exitSelection()
                }
            }
    }

    private var withSingleConfirmations: some View {
        withEditSheets
            .confirmationDialog(
                "Delete \(pendingDelete?.displayName ?? "contact")?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible,
                presenting: pendingDelete
            ) { contact in
                Button("Delete contact", role: .destructive) {
                    Task {
                        do {
                            try await store.delete(env.api, id: contact.id)
                            closeDeleted([contact.id])
                        } catch {
                            actionError = error.localizedDescription
                        }
                    }
                }
            } message: { _ in
                Text("This removes them from your workspace and every campaign. This can't be undone.")
            }
            .confirmationDialog(
                "Mark \(pendingResubscribe?.displayName ?? "contact") as subscribed?",
                isPresented: Binding(get: { pendingResubscribe != nil }, set: { if !$0 { pendingResubscribe = nil } }),
                titleVisibility: .visible,
                presenting: pendingResubscribe
            ) { contact in
                Button("Mark subscribed") { setSubscription(contact, to: true) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Campaigns may email them again. If their address is on the suppression list it stays suppressed and is still skipped.")
            }
            .alert("Couldn't update contact", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(actionError ?? "")
            }
    }

    private var withBulkConfirmation: some View {
        withSingleConfirmations
            .confirmationDialog(
                pendingBulk.map(bulkTitle) ?? "",
                isPresented: Binding(get: { pendingBulk != nil }, set: { if !$0 { pendingBulk = nil } }),
                titleVisibility: .visible,
                presenting: pendingBulk
            ) { (pending: PendingBulk) in
                Button(bulkButton(pending), role: pending.kind == .delete ? ButtonRole.destructive : nil) {
                    if pending.kind == .delete { Task { await runBulk(pending) } } else { submitSubscription(pending) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { (pending: PendingBulk) in
                Text(bulkMessage(pending))
            }
            .alert("Warmbly", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(notice ?? "") }
    }

    private var withOtherSheets: some View {
        withBulkConfirmation
            .sheet(item: $selectionSheet) { item in
                ContactSelectionActionSheet(item: item) { accepted in
                    // Ends the selection only after the reviewed request was accepted, in the workspace it was made in.
                    guard env.session.workspaceOwner == item.grant.target.owner else { return }
                    if accepted, store.selectionMode { store.exitSelection() }
                    await store.load(env.api)
                }
            }
            .sheet(item: $tool) { tool in
                toolSheet(tool)
            }
            .sheet(item: $exportGrant) { ContactExportSheet(grant: $0) }
    }

    private var withLoadEffects: some View {
        withOtherSheets
            .task(id: store.query) {
                // First run loads immediately; subsequent runs debounce typing.
                if store.hasLoaded {
                    try? await Task.sleep(for: .milliseconds(350))
                }
                guard !Task.isCancelled else { return }
                await store.load(env.api)
            }
            .task { await categoryStore.load(env.api) }
            .task { await subscription.capture(env.session) }
            .onChange(of: env.session.shellIdentity) {
                pendingBulk = nil
                rescopeSubscription()
            }
    }

    private var withWorkspaceEffects: some View {
        withLoadEffects
            .task(id: env.session.currentOrgID) {
                let org = env.session.currentOrgID
                if let shown = viewOrg, shown != org {
                    // Nothing chosen in the last workspace (scope, filters, selection, layout) applies here.
                    closeDeleted(Set(store.contacts.map(\.id)))
                    store.resetForWorkspace()
                    criteriaOptions = ContactCriteriaOptions()
                    await store.load(env.api)
                    await categoryStore.load(env.api)
                }
                viewOrg = org
                await store.loadView(env.api)
            }
            .onChange(of: env.session.workspaceOwner) {
                // A confirmation asked in one workspace or account never runs in another.
                pendingBulk = nil
                rescopeSubscription()
                bulkEditTarget = nil
                researchTarget = nil
                selectionSheet = nil
            }
    }

    private var withSelectionEffects: some View {
        withWorkspaceEffects
            .onChange(of: store.selectionMode) { _, selecting in
                if selecting, canEnrich, store.apolloConnections.isEmpty { Task { await store.loadApolloConnections(env.api) } }
            }
            .onChange(of: store.scope) {
                store.exitSelection()
                Task { await store.load(env.api) }
            }
            .onChange(of: store.query) {
                // "Every match" means the search it was chosen under; a new search starts over.
                if store.allMatching { store.exitSelection() }
            }
            .onChange(of: store.filters) { old, new in
                store.exitSelection()
                Task { await store.load(env.api) }
                if old.wireSort != new.wireSort {
                    Task { await store.saveSort(env.api) }
                }
            }
            .onChange(of: pulseKey) {
                Task { await store.load(env.api) }
            }
            .onChange(of: env.realtime.pulse(for: .me)) {
                Task { await categoryStore.load(env.api) }
            }
            .sensoryFeedback(.impact(weight: .light), trigger: sidebarOpen)
            .sensoryFeedback(.selection, trigger: store.scope)
            .sensoryFeedback(.impact(weight: .medium), trigger: store.selectionMode)
    }

    // MARK: Main pane

    private var mainPane: some View {
        VStack(spacing: 0) {
            if store.selectionMode { selectionHeader } else { searchBar }
            if !store.selectionMode {
                ContactFilterChipsBar(
                    chips: store.filters.chips(categories: categoryStore.categories, options: criteriaOptions, fixedCampaign: nil),
                    onRemove: { store.applyFilters(store.filters.removing($0), campaignsAllowed: canPickCampaigns) },
                    onClear: { store.applyFilters(store.filters.clearingCriteria(), campaignsAllowed: canPickCampaigns) },
                    onEdit: { showFilters = true }
                )
                .task(id: store.filters.segmentIDs.isEmpty && store.filters.campaignIDs.isEmpty) {
                    // Chips name their segments and campaigns once a saved or restored filter carries ids.
                    guard !store.filters.segmentIDs.isEmpty || !store.filters.campaignIDs.isEmpty else { return }
                    await criteriaOptions.load(env.api, org: env.session.currentOrgID, segments: true, campaigns: canPickCampaigns)
                }
            }
            scopeCaption
            reloadBanner
            subscriptionBanner
            if !store.selectionMode {
                AdvisorSurfaceBar(store: advisor, surface: .contacts, noun: "contact", nounPlural: "contacts") {
                    advisorRevision += 1
                }
            }
            list
        }
        .advisorSurfaceFindings(advisor, surface: .contacts, revision: advisorRevision)
        #if DEBUG
        // Scripted debug runs can open the drawer (WARMBLY_DEBUG_DRAWER=1).
        .onAppear {
            let debug = ProcessInfo.processInfo.environment
            if debug["WARMBLY_DEBUG_DRAWER"] != nil { openSidebar() }
            if let raw = debug["WARMBLY_DEBUG_SORT"], let sort = ContactSort(rawValue: raw) { store.filters.sortBy = sort }
        }
        // WARMBLY_DEBUG_CONTACT opens the contact whose name or address contains it.
        .onChange(of: store.hasLoaded) { _, loaded in
            guard loaded, path.isEmpty, openContact == nil, let match = ProcessInfo.processInfo.environment["WARMBLY_DEBUG_CONTACT"],
                  let contact = store.contacts.first(where: { $0.displayName.localizedCaseInsensitiveContains(match) || ($0.email ?? "").localizedCaseInsensitiveContains(match) })
            else { return }
            open(contact)
        }
        #endif
        .background(WTheme.canvas)
        .overlay(alignment: .bottom) {
            if store.selectionMode {
                ContactSelectionBar(
                    count: store.selectedCount,
                    onEdit: { bulkEditTarget = target() },
                    onDelete: { ask(.delete) },
                    actions: bulkActions,
                    canWrite: canManage
                )
                .disabled(bulkBusy)
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 25)
                .onEnded { value in
                    // Gmail's edge swipe: open the drawer from the left edge.
                    if !sidebarOpen, !store.selectionMode, value.startLocation.x < 44, value.translation.width > 70 {
                        openSidebar()
                    }
                }
        )
    }

    // MARK: Header

    private var searchBar: some View {
        @Bindable var store = store
        return GlassHeaderBar(
            title: store.isNarrowed ? "Filtered" : store.scope.title,
            subtitle: subtitle,
            query: $store.query,
            searchPrompt: "Search contacts",
            searchFocused: $searchFocused,
            menuLabel: "Open contacts menu",
            onMenu: openSidebar
        ) {
            filterButton
            ContactsToolsMenu(customized: store.viewCustomized, onExport: canExport ? { openExport(selected: false) } : nil) { tool = $0 }
            if canManage {
                HeaderPrimaryButton(symbol: "plus", label: "New contact") { showCreate = true }
            }
        }
    }

    private var subtitle: Text? {
        if store.isNarrowed, store.hasLoaded, let count = store.totalCount {
            return Text("\(WFormat.compact(count)) found")
        }
        guard let count = scopeCount else { return nil }
        return Text("\(WFormat.compact(count)) contact\(count == 1 ? "" : "s")")
    }

    private var filterButton: some View {
        GlassCircleButton(symbol: "line.3.horizontal.decrease", label: "Filters", tint: store.hasFilters ? WTheme.accent : WTheme.ink) {
            showFilters = true
        }
        .overlay(alignment: .topTrailing) {
            if store.filters.activeCount > 0 {
                Text("\(store.filters.activeCount)")
                    .font(.system(size: 10.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .frame(minWidth: 17, minHeight: 17)
                    .background(WTheme.accent, in: Circle())
                    .offset(x: 3, y: -3)
                    .transition(.scale.combined(with: .opacity))
            }
        }
    }

    // MARK: Selection header

    @ViewBuilder
    private var selectionHeader: some View {
        HStack(spacing: 12) {
            Button("Done") { store.exitSelection() }
                .buttonStyle(InkButtonStyle(size: .small))
            Spacer()
            Text("\(store.selectedCount.formatted()) selected")
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
                .contentTransition(.numericText())
            Spacer()
            Button(store.allLoadedSelected ? "Clear" : "Select all") { store.selectAllLoaded() }
                .buttonStyle(OutlineButtonStyle(size: .small))
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .padding(.top, 4)
        .padding(.bottom, store.canSelectAllMatching || store.allMatching ? 0 : 6)
        allMatchingBanner
    }

    /// Offers every match once the loaded page is ticked, then says what is covered.
    @ViewBuilder
    private var allMatchingBanner: some View {
        if store.allMatching {
            HStack(spacing: 6) {
                Text("All \(store.selectedCount.formatted()) matching contacts are selected.")
                Button("Only loaded rows") { store.exitSelection(); store.enterSelection(); store.selectAllLoaded() }
                    .fontWeight(.semibold)
            }
            .font(.system(size: 12.5))
            .foregroundStyle(WTheme.inkSecondary)
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        } else if store.canSelectAllMatching, store.allLoadedSelected, let total = store.totalCount {
            Button {
                if !store.selectAllMatching() {
                notice = "That search matches more than \(ContactActionTarget.maxAllMatching.formatted()) contacts. Narrow it with a filter to act on every match."
            }
            } label: {
                Text("Select all \(total.formatted()) matching contacts")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(WTheme.accent)
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 6)
        }
    }

    // MARK: Bulk actions

    /// The selection bar's More menu, limited to what this member may do.
    private var bulkActions: [ContactBulkMenuAction] {
        var items: [ContactBulkMenuAction] = []
        if canManage {
            items.append(ContactBulkMenuAction(title: "Mark subscribed", symbol: "bell") { ask(.subscribe) })
            items.append(ContactBulkMenuAction(title: "Unsubscribe", symbol: "bell.slash") { ask(.unsubscribe) })
        }
        // The shared set; Research keeps this screen's own flow and Apollo opens the shared reviewed run.
        items += ContactSelectionMenu.items(ContactSelectionAccess(session: env.session), apollo: store.apolloConnections) { choice in
            openShared(choice)
        }
        if canExport {
            items.append(ContactBulkMenuAction(title: "Export", symbol: "square.and.arrow.up") { openExport(selected: true) })
        }
        return items
    }

    /// Export needs only View contacts, so read-only members get it without edit or delete.
    private var canExport: Bool { ContactExportAccess.allowed(env.session) }

    /// Freezes an export of the ticked rows, or of the list as shown when `selected` is false.
    private func openExport(selected: Bool, row: Contact? = nil) {
        let current = store.showsCurrentSearch ? store.searchBody() : nil
        let pick: ContactExportPick
        if let row {
            pick = .ids([row.id])
        } else if selected {
            guard let target = store.actionTarget(owner: env.session.workspaceOwner) else {
                notice = "Tick at least one contact first."
                return
            }
            let complete = current != nil && !store.hasMore && store.totalCount == store.contacts.count
            pick = ContactExportPick.from(target.selection, count: target.count, current: current,
                                          loaded: store.contacts.map(\.id), complete: complete)
        } else {
            pick = .none
        }
        let names = Dictionary(store.contacts.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        guard let grant = ContactExportGrant(session: env.session, context: .workspace, pick: pick, names: names,
                                             filters: current, filteredCount: current == nil ? nil : store.totalCount,
                                             wholeCount: store.counts?.total, criteria: criteriaLines) else {
            notice = "Your role can't export contacts in this workspace."
            return
        }
        exportGrant = grant
    }

    /// Routes a shared menu choice over the selection frozen now.
    private func openShared(_ choice: ContactSelectionMenu.Action) {
        switch choice {
        case .research:
            askResearch()
        case let .apollo(connectionID, _):
            guard let connection = store.apolloConnections.first(where: { $0.id == connectionID }) else { return }
            guard let target = target() else { return }
            if let refusal = ContactSelectionActionSheet.refusal(choice, count: target.count) {
                notice = refusal
                return
            }
            let names = Dictionary(store.contacts.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
            selectionSheet = ContactSelectionSheetItem(action: choice,
                                                       grant: ContactSelectionGrant(contacts: target, session: env.session,
                                                                                    names: names, criteria: criteriaLines),
                                                       connection: connection)
        default:
            guard let target = target() else { return }
            let names = Dictionary(store.contacts.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
            selectionSheet = ContactSelectionSheetItem(action: choice,
                                                       grant: ContactSelectionGrant(contacts: target, session: env.session,
                                                                                    names: names, criteria: criteriaLines))
        }
    }

    /// One row, frozen for the member on screen, for a row menu action.
    private func openSingle(_ choice: ContactSelectionMenu.Action, _ contact: Contact) {
        guard let grant = ContactSelectionGrant.single(id: contact.id, name: contact.displayName, session: env.session) else { return }
        selectionSheet = ContactSelectionSheetItem(action: choice, grant: grant)
    }

    /// The list as the member sees it, in words, for a selection of every match.
    private var criteriaLines: [String] {
        var lines = ["Showing: \(store.isNarrowed ? "Filtered" : store.scope.title)"]
        let query = store.query.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { lines.append("Search: “\(query)”") }
        lines += store.filters.chips(categories: categoryStore.categories, options: criteriaOptions, fixedCampaign: nil).map(\.text)
        return lines
    }

    /// Whether the bulk sheet may offer campaigns: listing them takes the campaigns read role.
    private var canPickCampaigns: Bool { env.session.can(.viewCampaigns) }

    /// The selection as it stands, frozen for a confirmation; nil (with a reason) when none can run.
    private func target() -> ContactActionTarget? {
        guard !bulkBusy else { return nil }
        guard let target = store.actionTarget(owner: env.session.workspaceOwner) else { return nil }
        if let problem = target.limitProblem {
            notice = problem
            return nil
        }
        return target
    }

    private func ask(_ kind: PendingBulk.Kind) {
        guard let target = target() else { return }
        pendingBulk = PendingBulk(kind: kind, target: target, access: env.session.shellIdentity)
    }

    /// Research takes at most `ContactResearchAccess.maxBatch` contacts; a larger selection is never trimmed silently.
    private func askResearch() {
        guard let target = target() else { return }
        guard target.count <= ContactResearchAccess.maxBatch else {
            notice = "Research takes up to \(ContactResearchAccess.maxBatch.formatted()) contacts at a time, counted after the ones you unticked. Narrow the selection and try again."
            return
        }
        researchTarget = target
    }

    /// Runs a confirmed call only in the workspace, and for the member, it was confirmed by.
    private func bound<T: Sendable>(_ target: ContactActionTarget, _ call: () async throws -> T) async throws -> T {
        guard env.session.workspaceOwner == target.owner else {
            throw WorkspaceIssue("The workspace changed since you confirmed this, so nothing was sent.")
        }
        return try await WorkspaceContext.$owner.withValue(target.owner) { try await call() }
    }

    private func bulkTitle(_ pending: PendingBulk) -> String {
        let who = pending.target.phrase
        switch pending.kind {
        case .delete: return "Delete \(who)?"
        case .subscribe: return "Mark \(who) as subscribed?"
        case .unsubscribe: return "Unsubscribe \(who)?"
        }
    }

    private func bulkButton(_ pending: PendingBulk) -> String {
        let n = pending.target.count.formatted()
        switch pending.kind {
        case .delete: return "Delete \(n)"
        case .subscribe: return "Mark \(n) subscribed"
        case .unsubscribe: return "Unsubscribe \(n)"
        }
    }

    private func bulkMessage(_ pending: PendingBulk) -> String {
        let scope = pending.target.allMatching
            ? " It applies to every contact matching this search when it runs, minus the ones you unticked, so the number can differ if contacts changed."
            : ""
        switch pending.kind {
        case .delete:
            return "They are removed from your workspace and every campaign. This can't be undone." + scope
        case .subscribe:
            return "Campaigns may email them again. Addresses on the suppression list (unsubscribe requests, bounces, complaints and blocked domains) stay suppressed and are still skipped." + scope
        case .unsubscribe:
            return "Campaigns stop emailing them until someone marks them subscribed again." + scope
        }
    }

    private func runBulk(_ pending: PendingBulk) async {
        guard !bulkBusy else { return }
        bulkBusy = true
        defer { bulkBusy = false }
        let target = pending.target
        do {
            switch pending.kind {
            case .delete:
                let removed = try await bound(target) { try await store.bulkDelete(env.api, selection: target.selection) }
                closeDeleted(removed)
                store.exitSelection()
                if target.allMatching { await store.load(env.api) }
            case .subscribe, .unsubscribe:
                // Keyed separately below, so an uncertain answer is never folded into this path.
                return
            }
        } catch {
            // Nothing is retried on its own: a lost answer may still have been applied.
            actionError = Self.failureText(error)
            await store.load(env.api)
        }
    }

    // MARK: Subscription

    /// Pull to refresh: the list and the page's Advisor read, once each.
    private func refreshList() async {
        advisorRevision += 1
        await store.load(env.api)
    }

    /// The member, workspace or access changed: an uncertain change stays on record, the sign-in is read again.
    private func rescopeSubscription() {
        subscription.rescope()
        Task { await subscription.capture(env.session) }
    }

    /// Prepares the confirmed subscribe or unsubscribe: the uncertain request again when unchanged, else a new keyed one.
    private func submitSubscription(_ pending: PendingBulk) {
        guard pending.kind != .delete, !bulkBusy, !subscription.busy else { return }
        guard env.session.workspaceOwner == pending.target.owner, env.session.shellIdentity == pending.access,
              !env.session.isSwitchingOrganization else {
            subscription.block(WorkspaceAsk<Void>.outdated)
            settleSubscription()
            return
        }
        guard canManage else {
            subscription.block("Your role no longer allows changing contacts, so nothing was sent.")
            settleSubscription()
            return
        }
        let subscribed = pending.kind == .subscribe
        let edit = pending.target.selection.edit { $0.subscribe = subscribed }
        guard let intent = subscription.prepare(edit, owner: pending.target.owner, access: pending.access) else {
            settleSubscription()
            return
        }
        subscriptionAsked = pending
        Task { await sendSubscription(intent, pending) }
    }

    /// The explicit resend of an uncertain change, with the same bytes and key.
    private func resendSubscription() {
        guard let asked = subscriptionAsked, let intent = subscription.again() else {
            settleSubscription()
            return
        }
        Task { await sendSubscription(intent, asked) }
    }

    private func sendSubscription(_ intent: ContactBulkIntent, _ pending: PendingBulk) async {
        guard !bulkBusy, let attempt = subscription.begin(intent) else { return }
        bulkBusy = true
        defer { bulkBusy = false }
        let target = pending.target
        let verb = pending.kind == .subscribe ? "marking \(target.phrase) subscribed" : "unsubscribing \(target.phrase)"
        let lostText = "Warmbly didn't confirm \(verb), so it may or may not have applied. The list was refreshed; check these contacts, then send the same request again to ask Warmbly how it ended."
        do {
            _ = try await intent.send(env.session)
        } catch {
            let uncertain = subscription.fail(error, lostText: lostText, attempt: attempt)
            // Nothing from this attempt touches a workspace or account it wasn't made in.
            guard env.session.workspaceOwner == target.owner else { return }
            if uncertain { await store.load(env.api) } else { settleSubscription() }
            return
        }
        guard subscription.succeeded(attempt) else { return }
        subscriptionAsked = nil
        guard env.session.workspaceOwner == target.owner else { return }
        store.exitSelection()
        await store.load(env.api)
        // The answer carries hydrated rows or nothing, never how many changed.
        notice = pending.kind == .subscribe
            ? "Warmbly accepted marking \(target.phrase) subscribed. Suppressed addresses stay suppressed."
            : "Warmbly accepted unsubscribing \(target.phrase)."
    }

    /// A settled refusal goes to the alert; an uncertain outcome stays in the banner with its actions.
    private func settleSubscription() {
        guard !subscription.uncertain, let failure = subscription.failure else { return }
        actionError = failure.message
        subscription.clearSettled()
        subscriptionAsked = nil
    }

    @ViewBuilder
    private var subscriptionBanner: some View {
        if subscription.uncertain, let failure = subscription.failure,
           subscription.pending?.owner == env.session.workspaceOwner {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "questionmark.circle.fill").foregroundStyle(WTheme.warning)
                    Text(failure.message)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ContactBulkUncertainActions(send: subscription, what: "these contacts",
                                            check: { Task { await store.load(env.api) } },
                                            resend: { resendSubscription() })
                    .font(.system(size: 13, weight: .semibold))
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(WTheme.raised)
        }
    }

    /// The server's reason, plus whether the change may still have landed.
    private static func failureText(_ error: Error) -> String {
        let reason = error.localizedDescription
        switch error as? APIError {
        case .network?, .decoding?:
            return "\(reason) The change may have been applied anyway; the list has been reloaded so you can check before trying again."
        default:
            return reason
        }
    }

    // MARK: Tools

    @ViewBuilder
    private func toolSheet(_ tool: ContactsTool) -> some View {
        switch tool {
        case .layout:
            ContactRowLayoutSheet(store: store)
        case .data:
            NavigationStack { ContactDataView().toolbar { doneButton } }
        case .labels:
            NavigationStack { ContactLabelsView().toolbar { doneButton } }
                .onDisappear { Task { await categoryStore.load(env.api) } }
        case .segments:
            NavigationStack { SegmentsView().toolbar { doneButton } }
        case .suppressions:
            NavigationStack { SuppressionsView().toolbar { doneButton } }
        }
    }

    private var doneButton: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) { Button("Done") { tool = nil } }
    }

    // MARK: Scope caption

    @ViewBuilder
    private var scopeCaption: some View {
        if store.isSearching, store.hasLoaded {
            SearchResultsLine(count: store.totalCount ?? 0)
        }
    }

    /// The rows on screen answer an earlier search when a reload failed; say so and offer it again.
    @ViewBuilder
    private var reloadBanner: some View {
        if let problem = store.reloadError {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WTheme.warning)
                Text("Showing earlier results. \(problem)")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(3)
                Spacer(minLength: 8)
                Button("Retry") { Task { await store.load(env.api) } }
                    .font(.system(size: 13, weight: .semibold))
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 16)
            .background(WTheme.raised)
        }
    }

    /// The drawer count matching the current scope, for the caption.
    private var scopeCount: Int? {
        switch store.scope {
        case .all: store.allCount
        case .subscribed: store.subscribedCount
        case .unsubscribed: store.unsubscribedCount
        case .inCampaign: store.inCampaignCount
        case .notContacted: store.notContactedCount
        case let .category(id, _): store.categoryCount(id)
        }
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        if !store.hasLoaded, store.errorMessage == nil {
            ScrollView { SkeletonRows(rows: 10) }
        } else if let error = store.errorMessage, store.contacts.isEmpty {
            ErrorStateView(title: "Couldn't load contacts", message: error) {
                await store.load(env.api)
            }
        } else if store.contacts.isEmpty {
            emptyState
        } else {
            List {
                ForEach(ContactSection.build(store.contacts, sort: store.filters.sectionSort)) { section in
                    Section {
                        ForEach(Array(section.contacts.enumerated()), id: \.element.id) { offset, contact in
                            row(contact)
                                .reveal(rowsShown, min(section.start + offset, 8))
                        }
                    } header: {
                        if let title = section.title { sectionHeader(title) }
                    }
                }
                if store.hasMore, store.loadMoreFailed {
                    Button {
                        Task { await store.loadMore(env.api) }
                    } label: {
                        Label("Couldn't load more. Tap to try again.", systemImage: "arrow.clockwise")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(WTheme.accent)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .listRowSeparator(.hidden)
                    .listRowBackground(WTheme.canvas)
                } else if store.hasMore {
                    HStack(spacing: 8) {
                        Spacer()
                        ProgressView().controlSize(.small)
                        Text("Loading more…")
                            .font(WFont.meta(11, weight: .medium))
                            .foregroundStyle(WTheme.inkTertiary)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .listRowSeparator(.hidden)
                    .listRowBackground(WTheme.canvas)
                    .onAppear {
                        Task { await store.loadMore(env.api) }
                    }
                } else {
                    endMarker
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(WTheme.canvas)
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await refreshList() }
            .listSectionSpacing(0)
            .environment(\.defaultMinListHeaderHeight, 0)
            .onAppear { rowsShown = true }
        }
    }

    /// End-of-list marker: the exact total for this scope/search.
    private var endMarker: some View {
        let count = store.totalCount ?? store.contacts.count
        return HStack {
            Spacer()
            Text("\(count) contact\(count == 1 ? "" : "s")")
                .font(.system(size: 13))
                .monospacedDigit()
                .foregroundStyle(WTheme.inkTertiary)
            Spacer()
        }
        .padding(.top, 14)
        .padding(.bottom, 90)
        .listRowSeparator(.hidden)
        .listRowBackground(WTheme.canvas)
    }

    @ViewBuilder
    private var emptyState: some View {
        if store.isSearching || store.hasFilters {
            EmptyStateView(title: "No matching contacts", message: "Try a different search or loosen your filters.")
        } else {
            switch store.scope {
            case .subscribed:
                EmptyStateView(title: "No subscribed contacts", message: "Subscribed contacts show up here.")
            case .unsubscribed:
                EmptyStateView(title: "Nobody unsubscribed", message: "Unsubscribed contacts show up here.")
            case .inCampaign:
                EmptyStateView(title: "No one in a campaign", message: "Contacts added to a campaign show up here.")
            case .notContacted:
                EmptyStateView(title: "Everyone's in a campaign", message: "Contacts not yet in any campaign show up here.")
            case .category:
                EmptyStateView(title: "Category is empty", message: "Tag contacts with this category to see them here.")
            case .all:
                if canManage {
                    EmptyStateView(
                        title: "No contacts yet",
                        message: "Add people one at a time, paste a list, or import a CSV or spreadsheet from More.",
                        ctaTitle: "Add contacts"
                    ) {
                        showCreate = true
                    }
                } else {
                    EmptyStateView(
                        title: "No contacts yet",
                        message: "Contacts your team adds will show up here."
                    )
                }
            }
        }
    }

    /// A sort heading that stays pinned while its rows scroll under it.
    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(WTheme.inkSecondary)
            .textCase(nil)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 6)
            .background(WTheme.canvas)
            .listRowInsets(EdgeInsets())
    }

    // MARK: Row

    private func row(_ contact: Contact) -> some View {
        Button {
            if store.selectionMode {
                store.toggleSelected(contact.id)
            } else {
                open(contact)
            }
        } label: {
            ContactRow(
                contact: contact,
                selecting: store.selectionMode,
                selected: store.isSelected(contact.id),
                details: store.rowDetails
            )
        }
        .buttonStyle(TapScaleStyle())
        .listRowBackground(store.isSelected(contact.id) ? WTheme.fill : isOpen(contact) ? WTheme.accentSoft : WTheme.canvas)
        .listRowSeparatorTint(WTheme.hairline)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if canManage, !store.selectionMode {
                Button {
                    editing = contact
                } label: {
                    Label("Labels and campaigns", systemImage: "tag")
                }
                .tint(WTheme.accent)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canManage, !store.selectionMode {
                Button {
                    pendingDelete = contact
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .tint(WTheme.negative)
                let subscribed = contact.subscribed != false
                Button {
                    toggleSubscription(contact, to: !subscribed)
                } label: {
                    Label(subscribed ? "Unsubscribe" : "Resubscribe", systemImage: subscribed ? "bell.slash" : "bell")
                }
                .tint(WTheme.warning)
                Button {
                    store.enterSelection(with: contact.id)
                } label: {
                    Label("Select", systemImage: "checkmark.circle")
                }
                .tint(WTheme.paused)
            }
        }
        .contextMenu {
            if canManage, !store.selectionMode {
                Button { editing = contact } label: { Label("Labels and campaigns", systemImage: "tag") }
                let subscribed = contact.subscribed != false
                Button {
                    toggleSubscription(contact, to: !subscribed)
                } label: {
                    Label(subscribed ? "Unsubscribe" : "Resubscribe", systemImage: subscribed ? "bell.slash" : "bell")
                }
                Button { store.enterSelection(with: contact.id) } label: { Label("Select", systemImage: "checkmark.circle") }
                Menu {
                    Button("Verify address", systemImage: "checkmark.seal") { openSingle(.verify, contact) }
                    Button("Mark deliverable", systemImage: "checkmark.circle") { openSingle(.markDeliverable, contact) }
                    Button("Mark undeliverable", systemImage: "xmark.octagon") { openSingle(.markUndeliverable, contact) }
                    Button("Add to segment", systemImage: "person.2.badge.plus") { openSingle(.segment, contact) }
                    if ContactSelectionAccess(session: env.session).push {
                        Button("Push to CRM", systemImage: "arrow.up.right.circle") { openSingle(.push, contact) }
                    }
                    if canExport {
                        Button("Export", systemImage: "square.and.arrow.up") { openExport(selected: true, row: contact) }
                    }
                } label: {
                    Label("More actions", systemImage: "ellipsis.circle")
                }
                Button(role: .destructive) { pendingDelete = contact } label: { Label("Delete", systemImage: "trash") }
            } else if !store.selectionMode {
                let push = ContactSelectionAccess(session: env.session).push
                if push {
                    Button("Push to CRM", systemImage: "arrow.up.right.circle") { openSingle(.push, contact) }
                }
                if canExport {
                    Button("Export", systemImage: "square.and.arrow.up") { openExport(selected: true, row: contact) }
                }
                if push || canExport {
                    Button { store.enterSelection(with: contact.id) } label: { Label("Select", systemImage: "checkmark.circle") }
                }
            }
        }
    }

    /// Unsubscribing applies at once; marking someone subscribed again asks first.
    private func toggleSubscription(_ contact: Contact, to subscribed: Bool) {
        if subscribed { pendingResubscribe = contact } else { setSubscription(contact, to: false) }
    }

    private func setSubscription(_ contact: Contact, to subscribed: Bool) {
        guard let owner = env.session.workspaceOwner else { return }
        Task {
            do {
                try await WorkspaceContext.$owner.withValue(owner) { try await store.setSubscribed(env.api, id: contact.id, subscribed) }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    // MARK: Drawer

    private func sidebar(topInset: CGFloat, revealed: Bool) -> some View {
        ContactsSidebar(
            store: store,
            categories: drawerCategories,
            selection: store.scope,
            topInset: topInset,
            revealed: revealed,
            onSelect: { scope in
                withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { store.scope = scope }
                // Let the highlight capsule slide to the tapped row before closing.
                closeSidebarSoon()
            },
            onVerification: { status in
                // A drill-down narrows to that verdict alone; the drawer count is the workspace total.
                withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) {
                    var only = store.filters.clearingCriteria()
                    only.verification = status
                    store.scope = .all
                    store.applyFilters(only, campaignsAllowed: canPickCampaigns)
                }
                closeSidebarSoon()
            }
        )
    }

    private func closeSidebarSoon() {
        Task {
            try? await Task.sleep(for: .milliseconds(280))
            closeSidebar()
        }
    }

    private func detail(_ contact: Contact) -> some View {
        ContactDetailView(
            contact: contact,
            listSubscribed: store.contacts.first(where: { $0.id == contact.id }).map { $0.subscribed != false }
        ) { updated in
            store.apply(updated)
        } onDeleted: { id in
            store.remove(id: id)
        }
    }

    /// Deleted from the list: out of the detail column and the stack too, wherever a resize moved it.
    private func closeDeleted(_ ids: Set<String>) {
        if let open = openContact, ids.contains(open.id) { openContact = nil }
        path.removeAll { ids.contains($0.id) }
    }

    /// Pushes on a narrow window, fills the detail column on a wide one.
    private func open(_ contact: Contact) {
        if layout.showsDetail {
            openContact = contact
        } else {
            path.append(contact)
        }
    }

    private func isOpen(_ contact: Contact) -> Bool {
        layout.showsDetail && openContact?.id == contact.id
    }

    private func openSidebar() {
        guard !layout.pinsSidebar else { return }
        searchFocused = false
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { sidebarOpen = true }
    }

    private func closeSidebar() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            sidebarOpen = false
        }
    }
}

/// Round hairline check that fills ink when on (row multi-select).
struct ContactCheckCircle: View {
    let on: Bool
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(on ? WTheme.ink : WTheme.hairlineStrong, lineWidth: 1.5)
            if on {
                Circle().fill(WTheme.ink)
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.45, weight: .semibold))
                    .foregroundStyle(WTheme.inkInverse)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .frame(width: size, height: size)
        .animation(.spring(response: 0.28, dampingFraction: 0.7), value: on)
    }
}

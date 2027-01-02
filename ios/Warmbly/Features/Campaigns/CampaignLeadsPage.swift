import SwiftUI

// The campaign Leads browser: the full contacts-style browse experience scoped
// to one campaign. A slide-in drawer (sky hero + status scopes with live counts
// + sliding capsule + edge-swipe), a search pill with advanced filters, dense
// rows that surface who is being processed right now, a pushed per-lead detail
// with the engagement funnel, multi-select with rich bulk edit + remove, and an
// add-leads picker. Leads search runs through POST /contacts/search (campaign_ids
// + lead_status + the shared advanced filters), so counts stay exact at scale,
// and it reloads on the contacts/campaigns realtime pulses so processing state
// and replies land live. Presented as a full-screen cover from the campaign hub.

// MARK: - Store

@MainActor
@Observable
final class CampaignLeadsStore {
    private(set) var leads: [CampaignLead] = []
    /// Hold and verdict per loaded lead, read from the same rows.
    private(set) var extras: [String: CampaignLeadExtra] = [:]
    /// Exact count for the current scope + search (`pagination.total`).
    private(set) var totalCount: Int?
    /// Per-status totals (the first page's lead_counts), kept for callers that read the short form.
    private(set) var counts: CampaignLeadCounts?
    /// The same block in full: every status plus the engagement totals.
    private(set) var funnel: CampaignLeadFunnelCounts?
    private(set) var nextCursor: String?
    private(set) var hasMore = false
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false
    /// A reload of a changed search failed while older rows stay on screen.
    private(set) var reloadError: String?
    /// The next page failed; the rows stay and the footer offers it again.
    private(set) var loadMoreFailed = false
    /// The server handed back a page marker already read or a page with nothing new; paging stops until a reload.
    private(set) var pagingStalled = false
    /// Bumped when the list answered 401/403/404, so open sheets acting on it close.
    private(set) var accessLostRevision = 0

    var scope: CampaignLeadBrowse = .all
    var query = ""
    /// Advanced criteria from the shared filter sheet, layered on scope + search.
    var filters = ContactAdvancedFilters()

    // Multi-select
    var selectionMode = false
    private(set) var selected: Set<String> = []
    /// Every lead the frozen search matches, not only the loaded rows.
    private(set) var allMatching = false
    /// Rows unticked after choosing every match.
    private(set) var excluded: Set<String> = []
    /// The search "every match" was chosen under; it is never widened to a later one.
    private var allMatchingBody: ContactSearchBody?
    private var allMatchingCampaign: String?

    /// Campaigns for the bulk add/remove pickers (fetched lazily).
    private(set) var campaignOptions: [ContactMiniCampaign] = []

    private var generation = 0
    /// The campaign and encoded search the shown rows answer.
    private var loadedCampaign: String?
    private var loadedKey: Data?
    /// Member, access and campaign the rows were read for; a change voids rows and selection.
    private var boundScope: String?
    /// Page markers already followed for the shown search.
    private var seenCursors: Set<String> = []

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    var hasFilters: Bool { filters.isActive }

    func scopeCount(_ scope: CampaignLeadBrowse) -> Int { scope.count(funnel) ?? 0 }

    func extra(_ id: String) -> CampaignLeadExtra? { extras[id] }

    // MARK: Scope

    /// Binds the store to the member's access and campaign; a different one clears rows, counts and selection.
    func bind(_ key: String) {
        guard boundScope != key else { return }
        let hadScope = boundScope != nil
        boundScope = key
        guard hadScope else { return }
        generation += 1
        clearRows()
    }

    // MARK: Selection

    /// Ticked leads still on screen; a tick on a row a reload dropped never reaches an action.
    var actionIDs: [String] {
        let shown = Set(leads.map(\.id))
        return selected.filter { shown.contains($0) }.sorted()
    }

    var selectedCount: Int {
        if allMatching { return max(0, (totalCount ?? 0) - excluded.count) }
        return actionIDs.count
    }

    var allLoadedSelected: Bool {
        if allMatching { return excluded.isEmpty }
        return !leads.isEmpty && leads.allSatisfy { selected.contains($0.id) }
    }

    func isSelected(_ id: String) -> Bool { allMatching ? !excluded.contains(id) : selected.contains(id) }

    func toggleSelected(_ id: String) {
        if allMatching {
            if excluded.contains(id) { excluded.remove(id) } else { excluded.insert(id) }
        } else if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func enterSelection(with id: String? = nil) {
        withAnimation(.snappy) {
            selectionMode = true
            if let id, !allMatching { selected.insert(id) }
        }
    }

    func exitSelection() {
        withAnimation(.snappy) {
            selectionMode = false
            clearSelection()
        }
    }

    /// Unticks everything but stays in selection mode.
    func clearSelection() {
        selected.removeAll()
        allMatching = false
        excluded.removeAll()
        allMatchingBody = nil
        allMatchingCampaign = nil
    }

    /// Ticks exactly the loaded rows, replacing an all-matching selection.
    func selectLoaded() {
        withAnimation(.snappy) {
            clearSelection()
            selectionMode = true
            selected = Set(leads.map(\.id))
        }
    }

    /// Every match is offered only while the rows and total on screen answer the search as it stands, and more match than are loaded.
    func canSelectAllMatching(_ campaignID: String) -> Bool {
        guard !allMatching, showsCurrentSearch(campaignID), let total = totalCount else { return false }
        return total <= ContactActionTarget.maxAllMatching && (hasMore || total > leads.count)
    }

    /// Why every match can't be selected now, when more match than are loaded.
    func allMatchingRefusal(_ campaignID: String) -> String? {
        guard !allMatching, hasMore || (totalCount ?? 0) > leads.count else { return nil }
        guard showsCurrentSearch(campaignID) else { return "The list is still catching up with your search. Wait for it to load." }
        guard let total = totalCount else { return "The number of matching leads isn't known yet. Pull to refresh." }
        if total > ContactActionTarget.maxAllMatching {
            return "More than \(ContactActionTarget.maxAllMatching.formatted()) leads match. Narrow the search or filters to act on every match."
        }
        return nil
    }

    @discardableResult
    func selectAllMatching(_ campaignID: String) -> Bool {
        guard canSelectAllMatching(campaignID) else { return false }
        let body = searchBody(campaignID)
        guard body.campaignIDs == [campaignID] else { return false }
        withAnimation(.snappy) {
            clearSelection()
            selectionMode = true
            allMatching = true
            allMatchingBody = body
            allMatchingCampaign = campaignID
        }
        return true
    }

    /// The selection in wire terms: the frozen search for every match, else the ticked rows on screen.
    var selection: ContactSelection {
        if allMatching {
            guard let allMatchingBody else { return ContactSelection(contacts: []) }
            return ContactSelection(all: true, filters: allMatchingBody, exclude: excluded.isEmpty ? nil : excluded.sorted())
        }
        return ContactSelection(contacts: actionIDs)
    }

    /// The selection bound to its chooser, or nil if it could act beyond what's shown (stale search, unconfirmed total, other campaign, server limits).
    func actionTarget(owner: WorkspaceOwner?, campaignID: String) -> ContactActionTarget? {
        guard let owner, selectedCount > 0, loadedCampaign == campaignID else { return nil }
        let sel = selection
        if allMatching {
            guard showsCurrentSearch(campaignID), allMatchingCampaign == campaignID, totalCount != nil,
                  let frozen = allMatchingBody, frozen.campaignIDs == [campaignID],
                  Self.key(frozen) == loadedKey else { return nil }
        } else {
            guard !sel.contacts.isEmpty else { return nil }
        }
        let target = ContactActionTarget(owner: owner, selection: sel, count: selectedCount)
        return target.limitProblem == nil ? target : nil
    }

    /// Why `actionTarget` is nil for a non-empty selection, in words the member can act on.
    func targetRefusal(owner: WorkspaceOwner?, campaignID: String) -> String {
        if owner == nil { return "No workspace is open, so nothing was changed." }
        if selectedCount == 0 { return "Tick at least one lead first." }
        if allMatching {
            if !showsCurrentSearch(campaignID) || Self.key(allMatchingBody ?? ContactSearchBody()) != loadedKey {
                return "The search changed after you selected every match. Select again for the list on screen."
            }
            if totalCount == nil { return "The number of matching leads isn't confirmed. Pull to refresh, then select again." }
            if selectedCount > ContactActionTarget.maxAllMatching {
                return "More than \(ContactActionTarget.maxAllMatching.formatted()) leads match. Narrow the search to act on every match."
            }
        } else if actionIDs.count > ContactActionTarget.maxListed {
            return "Tick up to \(ContactActionTarget.maxListed.formatted()) leads at a time, or select every match of the search instead."
        }
        return "This selection can't be used as it is. Select the leads again."
    }

    // MARK: Loading

    /// The search for this campaign: its id stays fixed under every filter, and the drawer's status wins.
    func searchBody(_ campaignID: String) -> ContactSearchBody {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        var body = ContactSearchBody(query: trimmed.isEmpty ? nil : trimmed)
        var criteria = filters
        criteria.leadStatus = nil
        criteria.apply(to: &body, fixedCampaign: campaignID)
        body.leadStatus = scope.leadStatus
        return body
    }

    private static func key(_ body: ContactSearchBody) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(body)
    }

    /// The rows on screen answer the campaign and search the controls describe now.
    func showsCurrentSearch(_ campaignID: String) -> Bool {
        loadedCampaign == campaignID && loadedKey != nil && loadedKey == Self.key(searchBody(campaignID))
    }

    func load(_ api: APIClient, campaignID: String) async {
        generation += 1
        let gen = generation
        let bound = boundScope
        if loadedCampaign != nil, loadedCampaign != campaignID { clearRows() }
        let body = searchBody(campaignID)
        let key = Self.key(body)
        isLoading = true
        loadMoreFailed = false
        if !hasLoaded { errorMessage = nil }
        do {
            let page: CampaignLeadsSearchPage = try await api.post(
                "contacts/search",
                body: body,
                query: ["limit": "50"]
            )
            guard gen == generation, bound == boundScope else { return }
            let sameSearch = loadedCampaign == campaignID && loadedKey == key
            loadedCampaign = campaignID
            loadedKey = key
            var seen = Set<String>()
            let rows = page.data.filter { seen.insert($0.id).inserted }
            withAnimation(.snappy) {
                leads = rows
                extras = Dictionary(page.extras.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                totalCount = page.pagination?.total.map(Int.init)
                if let fresh = page.leadCounts { counts = fresh }
                if let fresh = page.funnel { funnel = fresh }
                nextCursor = page.pagination?.nextCursor
                hasMore = page.pagination?.hasMore ?? false
            }
            seenCursors = []
            pagingStalled = false
            // A different search drops the selection made over the old one.
            if !sameSearch { clearSelection() }
            errorMessage = nil
            reloadError = nil
            hasLoaded = true
            isLoading = false
        } catch {
            guard gen == generation, bound == boundScope else { return }
            isLoading = false
            if ContactsStore.lostAccess(error) {
                // The campaign or its leads are no longer this member's to see.
                clearRows()
                accessLostRevision += 1
                errorMessage = error.localizedDescription
            } else if !hasLoaded || leads.isEmpty {
                errorMessage = error.localizedDescription
            } else {
                reloadError = error.localizedDescription
            }
        }
    }

    func loadMore(_ api: APIClient, campaignID: String) async {
        guard hasMore, !isLoadingMore, !pagingStalled, let cursor = nextCursor, showsCurrentSearch(campaignID) else { return }
        guard !seenCursors.contains(cursor) else {
            pagingStalled = true
            hasMore = false
            return
        }
        let gen = generation
        let bound = boundScope
        let body = searchBody(campaignID)
        isLoadingMore = true
        loadMoreFailed = false
        defer { isLoadingMore = false }
        do {
            let page: CampaignLeadsSearchPage = try await api.post(
                "contacts/search",
                body: body,
                query: ["limit": "50", "cursor": cursor]
            )
            guard gen == generation, bound == boundScope, cursor == nextCursor, Self.key(body) == loadedKey else { return }
            seenCursors.insert(cursor)
            var seen = Set(leads.map(\.id))
            let fresh = page.data.filter { seen.insert($0.id).inserted }
            let next = page.pagination?.nextCursor
            let more = page.pagination?.hasMore ?? false
            // A marker that loops back or a page that adds nothing would page forever.
            let stalled = more && (fresh.isEmpty || next == nil || next == cursor || seenCursors.contains(next ?? ""))
            withAnimation(.snappy) {
                leads.append(contentsOf: fresh)
                for extra in page.extras where extras[extra.id] == nil { extras[extra.id] = extra }
                nextCursor = next
                hasMore = more && !stalled
            }
            pagingStalled = stalled
        } catch {
            guard gen == generation, bound == boundScope else { return }
            if ContactsStore.lostAccess(error) {
                clearRows()
                accessLostRevision += 1
                errorMessage = error.localizedDescription
            } else {
                loadMoreFailed = true
            }
        }
    }

    private func clearRows() {
        withAnimation(.snappy) {
            leads = []
            extras = [:]
            totalCount = nil
            counts = nil
            funnel = nil
            nextCursor = nil
            hasMore = false
        }
        loadedCampaign = nil
        loadedKey = nil
        seenCursors = []
        pagingStalled = false
        reloadError = nil
        hasLoaded = false
        exitSelection()
    }

    // MARK: Bulk

    /// Campaigns for the bulk add/remove pickers (id + name), fetched once.
    func loadCampaignOptions(_ api: APIClient) async {
        guard campaignOptions.isEmpty else { return }
        if let all = await ContactCampaignOptions.loadAll(api) { campaignOptions = all }
    }
}

// MARK: - Browser

struct CampaignLeadsPageView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let campaignID: String
    let campaignName: String
    let store: CampaignLeadsStore

    @State private var categoryStore = ContactCategoryStore()
    @State private var openLead: CampaignLead?
    @State private var heldLead: String?
    @State private var sidebarOpen = false
    @State private var sidebarDrag: CGFloat = 0
    @State private var showFilters = false
    @State private var showAddLeads = false
    @State private var viewPrefs = CampaignLeadViewStore()
    @State private var showColumns = false
    /// Selections frozen at tap for the sheet that acts on them.
    @State private var editTarget: CampaignLeadTarget?
    @State private var removeTarget: CampaignLeadTarget?
    @State private var holdTarget: CampaignLeadHoldTarget?
    @State private var replyTarget: ExternalReplyTarget?
    /// A shared selection action (verify, verdicts, research, Apollo, CRM push, segment) over its frozen leads.
    @State private var selectionSheet: ContactSelectionSheetItem?
    /// Apollo accounts the shared menu offers, read once per workspace.
    @State private var connections = ContactActionConnections()
    /// Why a selection action could not open, shown instead of acting on something else.
    @State private var selectionNotice: String?
    /// A realtime change arrived while selecting; the list reloads once the selection ends.
    @State private var pulseWaiting = false
    @State private var criteriaOptions = ContactCriteriaOptions()
    /// An export of these leads, frozen when it was asked for.
    @State private var exportGrant: ContactExportGrant?
    @FocusState private var searchFocused: Bool

    private static let sidebarWidth: CGFloat = 300
    /// Membership edits are writes, so a paused workspace or a read-only role never offers them.
    private var canManage: Bool { env.session.canAct(.manageContacts) }
    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var selectionAccess: ContactSelectionAccess { ContactSelectionAccess(session: env.session) }
    /// Selection serves membership edits, lead holds and the shared actions, whichever the member may take.
    private var canSelect: Bool { canManage || access.holdLeads || access.markReplied || selectionAccess.push || selectionAccess.research || canExport }
    /// Export needs only View contacts, so it never brings edit or remove with it.
    private var canExport: Bool { ContactExportAccess.allowed(env.session) }
    /// Member, access and campaign the list is bound to.
    private var bindKey: String { "\(env.session.shellIdentity)|\(campaignID)" }

    /// Sends bump .campaigns/.analytics together and lead membership bumps
    /// .contacts; summing them means one reload per event, never a double.
    private var reloadPulse: Int {
        env.realtime.pulse(for: .contacts) &+ env.realtime.pulse(for: .campaigns)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    mainPane
                        .scaleEffect(sidebarOpen ? 0.97 : 1, anchor: .trailing)
                    if sidebarOpen {
                        Color.black.opacity(0.28)
                            .ignoresSafeArea()
                            .transition(.opacity)
                            .onTapGesture { closeSidebar() }
                    }
                    drawer(topInset: geo.safeAreaInsets.top)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $openLead) { lead in
                CampaignLeadDetailView(campaignID: campaignID, campaignName: campaignName, lead: lead, store: store, columns: viewPrefs.columns)
            }
            .sheet(isPresented: $showFilters) {
                ContactFiltersSheet(
                    categories: categoryStore.categories,
                    initial: store.filters,
                    customFieldKeys: viewPrefs.customFieldKeys,
                    options: criteriaOptions,
                    fixedCampaign: campaignID,
                    offersLeadStatus: false
                ) { next in
                    let normalized = next.normalized(fixedCampaign: campaignID)
                    if normalized != store.filters { store.filters = normalized }
                }
                .presentationDetents([.large])
                .task { await criteriaOptions.load(env.api, org: env.session.currentOrgID, segments: true, campaigns: false) }
            }
            .sheet(item: $editTarget) { target in
                ContactBulkEditSheet(
                    ids: target.allMatching ? [] : target.contacts.selection.contacts,
                    categories: categoryStore.categories,
                    campaigns: env.session.can(.viewCampaigns) ? store.campaignOptions : [],
                    loadCampaigns: { if env.session.can(.viewCampaigns) { await store.loadCampaignOptions(env.api) } },
                    selection: target.allMatching ? target.contacts.selection : nil,
                    count: target.contacts.count,
                    scope: ContactBulkScope(kind: .campaign, name: campaignName),
                    onApplied: {
                        await store.load(env.api, campaignID: campaignID)
                        store.exitSelection()
                    }
                )
            }
            .sheet(item: $removeTarget) { target in
                CampaignLeadRemoveSheet(target: target) { accepted in
                    await store.load(env.api, campaignID: campaignID)
                    if accepted { store.exitSelection() }
                }
            }
            .sheet(item: $holdTarget) { target in
                CampaignLeadBulkHoldSheet(target: target) {
                    await store.load(env.api, campaignID: campaignID)
                }
            }
            .sheet(item: $replyTarget) { target in
                ExternalReplySheet(target: target) {
                    await store.load(env.api, campaignID: campaignID)
                    if store.selectionMode { store.exitSelection() }
                }
            }
            .sheet(item: $selectionSheet) { item in
                ContactSelectionActionSheet(item: item) { accepted in
                    await store.load(env.api, campaignID: campaignID)
                    // The selection stays after a failure so it can be tried again.
                    if accepted, store.selectionMode { store.exitSelection() }
                }
            }
            .sheet(item: $exportGrant) { ContactExportSheet(grant: $0) }
            .sheet(isPresented: $showAddLeads) {
                CampaignAddLeadsSheet(campaignID: campaignID, campaignName: campaignName) {
                    await store.load(env.api, campaignID: campaignID)
                }
            }
            .sheet(isPresented: $showColumns) {
                CampaignLeadViewSheet(view: viewPrefs, leads: store)
            }
            .alert("Can't use this selection", isPresented: Binding(
                get: { selectionNotice != nil },
                set: { if !$0 { selectionNotice = nil } }
            )) {
                Button("OK") {}
            } message: {
                Text(selectionNotice ?? "")
            }
        }
        .task {
            store.bind(bindKey)
            if !store.hasLoaded { await store.load(env.api, campaignID: campaignID) }
        }
        .task { await categoryStore.load(env.api) }
        .task(id: env.session.currentOrgID) {
            let wasLoaded = viewPrefs.loaded
            await viewPrefs.load(env.api, org: env.session.currentOrgID)
            // A saved sort applies once, while the member has not picked one here.
            if !wasLoaded, let saved = viewPrefs.savedSort, store.filters.wireSort == ContactAdvancedFilters().wireSort {
                var next = store.filters
                if next.applyWire(saved), next != store.filters { store.filters = next }
            }
        }
        .task(id: store.query) {
            guard store.hasLoaded else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await store.load(env.api, campaignID: campaignID)
        }
        .onChange(of: store.scope) {
            store.exitSelection()
            Task { await store.load(env.api, campaignID: campaignID) }
        }
        .onChange(of: store.filters) {
            store.exitSelection()
            Task { await store.load(env.api, campaignID: campaignID) }
        }
        .onChange(of: store.query) {
            // Ticks made over the previous search never reach the next one, even before it loads.
            if store.selectionMode { store.exitSelection() }
        }
        .onChange(of: reloadPulse) {
            // Rows don't move under a selection; the change lands when it ends.
            if store.selectionMode {
                pulseWaiting = true
            } else {
                Task { await store.load(env.api, campaignID: campaignID) }
            }
        }
        .onChange(of: store.selectionMode) { _, selecting in
            if selecting, selectionAccess.apollo { Task { await connections.load(env.session) } }
            guard !selecting, pulseWaiting else { return }
            pulseWaiting = false
            Task { await store.load(env.api, campaignID: campaignID) }
        }
        .onChange(of: bindKey) {
            connections.reset()
            closeActionSheets()
            store.bind(bindKey)
            Task { await store.load(env.api, campaignID: campaignID) }
        }
        .onChange(of: store.accessLostRevision) { closeActionSheets() }
        .onChange(of: canSelect) { _, allowed in if !allowed { store.exitSelection() } }
        .onChange(of: env.session.currentOrgID) { dismiss() }
        .sensoryFeedback(.impact(weight: .light), trigger: sidebarOpen)
        .sensoryFeedback(.selection, trigger: store.scope)
        .sensoryFeedback(.impact(weight: .medium), trigger: store.selectionMode)
    }

    // MARK: Main pane

    private var mainPane: some View {
        VStack(spacing: 0) {
            if store.selectionMode { selectionHeader } else { searchBar }
            if store.selectionMode { selectionInfo } else { chipsBar }
            scopeCaption
            reloadBanner
            list
        }
        .background(WTheme.canvas)
        .overlay(alignment: .bottom) {
            if store.selectionMode {
                CampaignLeadSelectionBar(
                    count: store.selectedCount,
                    approximate: store.allMatching,
                    canEdit: canManage,
                    canHold: access.holdLeads,
                    onEdit: { if let target = freeze() { editTarget = target } },
                    onRemove: { if let target = freeze() { removeTarget = target } },
                    onPause: { openHold(.pause) },
                    onResume: { openHold(.resume) },
                    actions: selectionActions
                )
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 25)
                .onEnded { value in
                    if !sidebarOpen, !store.selectionMode, value.startLocation.x < 44, value.translation.width > 70 {
                        openSidebar()
                    }
                }
        )
    }

    // MARK: Search pill

    private var searchBar: some View {
        @Bindable var store = store
        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Button {
                    openSidebar()
                } label: {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(WTheme.ink)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open leads menu")

                TextField("", text: $store.query, prompt: Text("Search leads").foregroundStyle(WTheme.inkTertiary))
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.ink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($searchFocused)

                if !store.query.isEmpty {
                    Button {
                        store.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }

                filterButton
                Button { showColumns = true } label: {
                    Image(systemName: "tablecells")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(viewPrefs.isDefault ? WTheme.inkTertiary : WTheme.ink)
                        .frame(width: 30, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Columns and sort")
                if canExport {
                    Button { openExport(selected: false) } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WTheme.inkTertiary)
                            .frame(width: 30, height: 38)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Export leads")
                }
                PresenceAvatars()
                    .padding(.trailing, 8)
            }
            .frame(height: 44)
            .background(WTheme.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))

            if canManage {
                Button {
                    showAddLeads = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(WTheme.inkInverse)
                        .frame(width: 44, height: 44)
                        .background(WTheme.ink, in: Circle())
                }
                .buttonStyle(TapScaleStyle())
                .accessibilityLabel("Add leads")
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .frame(width: 44, height: 44)
                    .background(WTheme.raised, in: Circle())
                    .overlay(Circle().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
            }
            .buttonStyle(TapScaleStyle())
            .accessibilityLabel("Close leads")
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    private var filterButton: some View {
        Button {
            showFilters = true
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(store.hasFilters ? WTheme.ink : WTheme.inkTertiary)
                    .frame(width: 32, height: 38)
                    .contentShape(Rectangle())
                if store.filters.activeCount > 0 {
                    Text("\(store.filters.activeCount)")
                        .font(WFont.meta(9, weight: .semibold))
                        .foregroundStyle(WTheme.inkInverse)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(WTheme.ink, in: Circle())
                        .offset(x: 4, y: 1)
                } else if store.hasFilters {
                    Circle().fill(WTheme.accent).frame(width: 6, height: 6).offset(x: 2, y: 3)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Filters")
    }

    // MARK: Selection header

    private var selectionHeader: some View {
        HStack(spacing: 12) {
            Button("Done") { store.exitSelection() }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .frame(minHeight: 44)
            Spacer()
            Text("\(store.allMatching ? "About " : "")\(store.selectedCount.formatted()) selected")
                .font(WFont.meta(13, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .monospacedDigit()
                .contentTransition(.numericText())
            Spacer()
            Menu {
                Button("Select loaded (\(store.leads.count.formatted()))", systemImage: "checklist") { store.selectLoaded() }
                    .disabled(store.leads.isEmpty || !store.showsCurrentSearch(campaignID))
                if store.canSelectAllMatching(campaignID), let total = store.totalCount {
                    Button("Select all \(total.formatted()) matching", systemImage: "checklist.checked") {
                        store.selectAllMatching(campaignID)
                    }
                }
                Button("Clear", systemImage: "xmark.circle") { withAnimation(.snappy) { store.clearSelection() } }
                    .disabled(store.selectedCount == 0)
            } label: {
                Text("Select")
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(minHeight: 44)
            }
            .accessibilityLabel("Selection options")
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    /// What the selection covers, and the next step toward every match where one is open.
    @ViewBuilder
    private var selectionInfo: some View {
        VStack(alignment: .leading, spacing: 6) {
            if store.allMatching {
                Text(allMatchingText)
                if store.leads.count < store.selectedCount {
                    Text("Only \(store.leads.count.formatted()) are loaded. Untick a row to leave it out.")
                        .foregroundStyle(WTheme.inkTertiary)
                }
            } else if store.allLoadedSelected, store.canSelectAllMatching(campaignID), let total = store.totalCount {
                Text("All \(store.leads.count.formatted()) loaded leads are ticked.")
                Button("Select all \(total.formatted()) matching") { store.selectAllMatching(campaignID) }
                    .font(.system(size: 13, weight: .semibold))
                    .frame(minHeight: 32)
            } else if store.allLoadedSelected, let refusal = store.allMatchingRefusal(campaignID) {
                Text(refusal)
            }
            if pulseWaiting {
                Text("This campaign's leads changed. Finish or pull to refresh to see it.")
                    .foregroundStyle(WTheme.inkTertiary)
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(WTheme.inkSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.bottom, 4)
    }

    private var allMatchingText: String {
        let total = (store.totalCount ?? 0).formatted()
        let unticked = store.excluded.isEmpty ? "" : ", minus \(store.excluded.count.formatted()) unticked"
        return "Every lead matching this search is selected: \(total) now\(unticked). Leads that join or leave \(campaignName) before you act change who is included."
    }

    // MARK: Caption

    /// Criteria that narrow the list; a sort alone narrows nothing.
    private var isNarrowed: Bool { store.filters.activeCount > 0 }

    private var scopeCaption: some View {
        HStack(spacing: 6) {
            Text(captionTitle)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            // The drawer's campaign total only describes an unfiltered list.
            if !store.isSearching, !isNarrowed, store.scopeCount(store.scope) > 0 {
                Text(WFormat.compact(store.scopeCount(store.scope)))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .contentTransition(.numericText())
            }
            Spacer()
            if store.isSearching || isNarrowed, store.showsCurrentSearch(campaignID), let count = store.totalCount {
                Text("\(count.formatted()) found")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    private var captionTitle: String {
        if store.isSearching { return "Search results" }
        if isNarrowed { return store.scope == .all ? "Filtered" : "\(store.scope.title), filtered" }
        return store.scope.title
    }

    private var chipsBar: some View {
        ContactFilterChipsBar(
            chips: store.filters.chips(categories: categoryStore.categories, options: criteriaOptions, fixedCampaign: campaignID),
            onRemove: { key in store.filters = store.filters.removing(key).normalized(fixedCampaign: campaignID) },
            onClear: { store.filters = store.filters.clearingCriteria() },
            onEdit: { showFilters = true }
        )
        .task(id: store.filters.segmentIDs.isEmpty) {
            guard !store.filters.segmentIDs.isEmpty else { return }
            await criteriaOptions.load(env.api, org: env.session.currentOrgID, segments: true, campaigns: false)
        }
    }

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
                Button("Retry") { Task { await store.load(env.api, campaignID: campaignID) } }
                    .font(.system(size: 13, weight: .semibold))
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 16)
            .background(WTheme.raised)
        }
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        if store.isLoading, !store.hasLoaded {
            ScrollView { SkeletonRows(rows: 10) }
        } else if let error = store.errorMessage, store.leads.isEmpty {
            ErrorStateView(title: "Couldn't load leads", message: error) {
                await store.load(env.api, campaignID: campaignID)
            }
        } else if store.leads.isEmpty {
            emptyState
        } else {
            List {
                ForEach(store.leads) { lead in
                    row(lead)
                }
                if store.hasMore, store.loadMoreFailed {
                    Button {
                        Task { await store.loadMore(env.api, campaignID: campaignID) }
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
                        Text("Loading more").font(WFont.meta(11.5)).foregroundStyle(WTheme.inkTertiary)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .listRowSeparator(.hidden)
                    .listRowBackground(WTheme.canvas)
                    .onAppear { Task { await store.loadMore(env.api, campaignID: campaignID) } }
                } else if store.pagingStalled {
                    Label("The list stopped loading more. Pull to refresh.", systemImage: "exclamationmark.triangle")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(WTheme.warning)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(.bottom, 90)
                        .listRowSeparator(.hidden)
                        .listRowBackground(WTheme.canvas)
                } else {
                    endMarker
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await pullToRefresh() }
        }
    }

    /// Clears the deferred realtime reload and loads, both on the main actor.
    @MainActor private func pullToRefresh() async {
        pulseWaiting = false
        await store.load(env.api, campaignID: campaignID)
    }

    private var endMarker: some View {
        let count = store.totalCount ?? store.leads.count
        return HStack {
            Spacer()
            Text("\(count.formatted()) lead\(count == 1 ? "" : "s")")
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
        if store.isSearching || isNarrowed {
            EmptyStateView(title: "No matching leads", message: "Try a different search or loosen your filters.")
        } else if store.scope == .all, canManage {
            EmptyStateView(
                title: "No leads yet",
                message: "Add contacts to this campaign to start sending.",
                ctaTitle: "Add leads"
            ) {
                showAddLeads = true
            }
        } else {
            EmptyStateView(title: store.scope.emptyTitle, message: store.scope.emptyMessage)
        }
    }

    // MARK: Row

    private func row(_ lead: CampaignLead) -> some View {
        Button {
            // Lifting the finger after a hold also taps the row, which would undo the selection it made.
            let held = heldLead == lead.id
            heldLead = nil
            if held, store.selectionMode { return }
            if store.selectionMode {
                store.toggleSelected(lead.id)
            } else {
                openLead = lead
            }
        } label: {
            CampaignLeadRow(
                lead: lead,
                columns: viewPrefs.columns,
                extra: store.extra(lead.id),
                selecting: store.selectionMode,
                selected: store.isSelected(lead.id)
            )
        }
        .buttonStyle(.plain)
        .listRowBackground(store.isSelected(lead.id) ? WTheme.fill : WTheme.canvas)
        .listRowSeparatorTint(WTheme.hairline)
        .listRowInsets(EdgeInsets(top: 4, leading: 18, bottom: 4, trailing: 18))
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.4).onEnded { _ in
                if !store.selectionMode, canSelect {
                    heldLead = lead.id
                    store.enterSelection(with: lead.id)
                }
            }
        )
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if !store.selectionMode, access.markReplied || lead.progress?.externalReply != nil {
                Button { openReply(lead) } label: {
                    Label(lead.progress?.externalReply == nil ? "Mark as replied" : "View reply", systemImage: "arrowshape.turn.up.left")
                }
                .tint(WTheme.positive)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canSelect, !store.selectionMode {
                if canManage { Button(role: .destructive) {
                    removeTarget = CampaignLeadTarget.single(lead, campaignID: campaignID, campaignName: campaignName, session: env.session)
                } label: {
                    Label("Remove", systemImage: "person.badge.minus")
                } }
                Button {
                    store.enterSelection(with: lead.id)
                } label: {
                    Label("Select", systemImage: "checkmark.circle")
                }
                .tint(WTheme.paused)
                if canExport {
                    Button { openExport(selected: true, row: lead) } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                    .tint(WTheme.accent)
                }
            }
        }
    }

    // MARK: Drawer

    private func drawer(topInset: CGFloat) -> some View {
        CampaignLeadsSidebar(
            store: store,
            campaignName: campaignName,
            selection: store.scope,
            topInset: topInset,
            revealed: sidebarOpen,
            onSelect: { scope in
                withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) {
                    // A status row shows that bucket; an engagement drill-down it replaced goes with it.
                    if store.filters.engagement != nil { store.filters.engagement = nil }
                    store.scope = scope
                }
                closeSidebarSoon()
            },
            onEngagement: { engagement in
                // The drawer's engagement total covers every lead, so the list it opens does too.
                withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) {
                    var only = store.filters.clearingCriteria()
                    only.engagement = engagement
                    store.scope = .all
                    if only != store.filters { store.filters = only }
                }
                closeSidebarSoon()
            }
        )
        .frame(width: Self.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(WTheme.canvas)
        .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: 26, topTrailingRadius: 26, style: .continuous))
        .overlay(
            UnevenRoundedRectangle(bottomTrailingRadius: 26, topTrailingRadius: 26, style: .continuous)
                .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
        )
        .ignoresSafeArea()
        .offset(x: drawerOffset)
        .gesture(
            DragGesture()
                .onChanged { value in sidebarDrag = min(0, value.translation.width) }
                .onEnded { value in
                    if value.translation.width < -80 || value.predictedEndTranslation.width < -160 {
                        closeSidebar()
                    } else {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { sidebarDrag = 0 }
                    }
                }
        )
    }

    private var drawerOffset: CGFloat {
        (sidebarOpen ? 0 : -Self.sidebarWidth - 40) + sidebarDrag
    }

    private func openSidebar() {
        searchFocused = false
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { sidebarOpen = true }
    }

    private func closeSidebar() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            sidebarOpen = false
            sidebarDrag = 0
        }
    }

    private func closeSidebarSoon() {
        Task {
            try? await Task.sleep(for: .milliseconds(280))
            closeSidebar()
        }
    }

    /// Freezes the selection as it stands for a sheet, or says why it can't be used.
    private func freeze() -> CampaignLeadTarget? {
        guard canSelect else {
            selectionNotice = "Your role no longer allows changing these leads."
            return nil
        }
        let owner = env.session.workspaceOwner
        guard let contacts = store.actionTarget(owner: owner, campaignID: campaignID) else {
            selectionNotice = store.targetRefusal(owner: owner, campaignID: campaignID)
            return nil
        }
        let names = Dictionary(store.leads.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        return CampaignLeadTarget(campaignID: campaignID, campaignName: campaignName, contacts: contacts,
                                  access: env.session.shellIdentity, names: names, criteria: criteriaLines)
    }

    /// The list as the member sees it, in words, for a selection of every match.
    private var criteriaLines: [String] {
        var lines = ["Campaign: \(campaignName)", "Status: \(store.scope.title)"]
        let query = store.query.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { lines.append("Search: “\(query)”") }
        lines += store.filters.chips(categories: categoryStore.categories, options: criteriaOptions, fixedCampaign: campaignID).map(\.text)
        if !store.excluded.isEmpty { lines.append("Unticked: \(store.excluded.count.formatted()) leads") }
        return lines
    }

    /// The selection bar's More menu: the shared actions the member may take, then Export.
    private var selectionActions: [ContactBulkMenuAction] {
        var items = ContactSelectionMenu.items(selectionAccess, apollo: connections.apollo) { openShared($0) }
        if access.markReplied {
            items.insert(ContactBulkMenuAction(title: "Mark as replied", symbol: "arrowshape.turn.up.left") { openReplySelection() }, at: 0)
        }
        if canExport {
            items.append(ContactBulkMenuAction(title: "Export", symbol: "square.and.arrow.up") { openExport(selected: true) })
        }
        return items
    }

    /// Freezes an export pinned to this campaign: the ticked leads, or the list as shown.
    private func openExport(selected: Bool, row: CampaignLead? = nil) {
        let owner = env.session.workspaceOwner
        let current = store.showsCurrentSearch(campaignID) ? store.searchBody(campaignID) : nil
        let pick: ContactExportPick
        if let row {
            pick = .ids([row.id])
        } else if selected {
            guard let target = store.actionTarget(owner: owner, campaignID: campaignID) else {
                selectionNotice = store.targetRefusal(owner: owner, campaignID: campaignID)
                return
            }
            let complete = current != nil && !store.hasMore && store.totalCount == store.leads.count
            pick = ContactExportPick.from(target.selection, count: target.count, current: current,
                                          loaded: store.leads.map(\.id), complete: complete)
        } else {
            pick = .none
        }
        let names = Dictionary(store.leads.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        guard let grant = ContactExportGrant(session: env.session, context: .campaign(campaignID, name: campaignName), pick: pick,
                                             names: names, filters: current, filteredCount: current == nil ? nil : store.totalCount,
                                             wholeCount: store.scopeCount(.all) > 0 ? store.scopeCount(.all) : nil,
                                             criteria: criteriaLines) else {
            selectionNotice = "Your role can't export leads in this workspace."
            return
        }
        exportGrant = grant
    }

    /// Opens a shared action over the selection frozen now; nothing widens while it is reviewed.
    private func openShared(_ choice: ContactSelectionMenu.Action) {
        guard let lead = freeze() else { return }
        if let refusal = ContactSelectionActionSheet.refusal(choice, count: lead.contacts.count) {
            selectionNotice = refusal
            return
        }
        var item = ContactSelectionSheetItem(action: choice, grant: ContactSelectionGrant(leads: lead, session: env.session))
        if case let .apollo(connectionID, _) = choice {
            guard let connection = connections.apollo.first(where: { $0.id == connectionID }) else { return }
            item.connection = connection
        }
        selectionSheet = item
    }

    /// Opens a bulk pause or resume for exactly the ticked rows on screen, never a capped or search-wide set.
    private func openHold(_ kind: CampaignLeadHoldTarget.Kind) {
        guard access.holdLeads else {
            selectionNotice = "Your role no longer allows pausing or resuming leads."
            return
        }
        let ids = store.actionIDs
        if let refusal = CampaignLeadHoldTarget.refusal(count: store.allMatching ? store.selectedCount : ids.count, allMatching: store.allMatching) {
            selectionNotice = refusal
            return
        }
        guard store.showsCurrentSearch(campaignID), let owner = env.session.workspaceOwner else {
            selectionNotice = "The list is still catching up with your search. Wait for it to load, then try again."
            return
        }
        let names = Dictionary(store.leads.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        holdTarget = CampaignLeadHoldTarget(
            kind: kind, campaignID: campaignID, campaignName: campaignName,
            leads: ids.map { CampaignLeadHoldTarget.Lead(id: $0, name: names[$0] ?? "Lead") },
            owner: owner, access: env.session.shellIdentity
        )
    }

    /// Marks exactly the ticked rows on screen as replied, never a search-wide set.
    private func openReplySelection() {
        let ids = store.actionIDs
        guard !store.allMatching, !ids.isEmpty, ids.count <= ExternalReplyTarget.bulkMax else {
            selectionNotice = ids.isEmpty && !store.allMatching ? "Tick at least one lead first." : "\(ExternalReplyTarget.bulkRefusal)."
            return
        }
        guard store.showsCurrentSearch(campaignID) else {
            selectionNotice = "The list is still catching up with your search. Wait for it to load, then try again."
            return
        }
        replyTarget = ExternalReplyTarget(
            campaignID: campaignID, campaignName: campaignName, contactIDs: ids,
            name: ids.count == 1 ? "1 selected lead" : "\(ids.count.formatted()) selected leads", session: env.session)
    }

    private func openReply(_ lead: CampaignLead) {
        replyTarget = ExternalReplyTarget(
            campaignID: campaignID, campaignName: campaignName, contactIDs: [lead.id], name: lead.displayName,
            reply: lead.progress?.externalReply, session: env.session)
    }

    /// The selection, role or list these sheets act on is gone.
    private func closeActionSheets() {
        editTarget = nil
        removeTarget = nil
        holdTarget = nil
        replyTarget = nil
        selectionSheet = nil
        selectionNotice = nil
        openLead = nil
        exportGrant = nil
    }
}

// MARK: - Row view

struct CampaignLeadRow: View {
    let lead: CampaignLead
    /// Saved column ids in order; a row draws only the ones it holds data for.
    var columns: [String] = CampaignLeadViewStore.defaults
    /// The live hold and address verdict from the same search row.
    var extra: CampaignLeadExtra? = nil
    var selecting: Bool = false
    var selected: Bool = false

    private var progress: CampaignLeadProgress? { lead.progress }
    private var shown: Set<String> { Set(columns) }

    /// Whether the secondary line already shows the company.
    private var companyInSecondary: Bool {
        !(lead.hasName && lead.email?.isEmpty == false)
            && !(shown.contains("current_step") && progress?.currentStep?.isEmpty == false)
            && shown.contains("company")
    }

    /// Every other chosen column with a value, in the saved order; the lead's page lists them in full.
    private var facts: [String] {
        columns.compactMap { id in
            if id == "company", companyInSecondary { return nil }
            return CampaignLeadColumn.fact(id, lead)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(selected ? WTheme.accent : Color(.tertiaryLabel))
                    .transition(.scale.combined(with: .opacity))
            }
            WAvatar(name: lead.displayName, seed: lead.id, size: 42)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(lead.displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if let extra, lead.email?.isEmpty == false {
                        ContactVerificationBadge(state: extra.verification)
                    }
                }
                secondaryLine
                engagementLine
                if let reply = progress?.externalReply { ExternalReplyBadge(reply: reply) }
                if !facts.isEmpty {
                    Text(facts.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    /// One secondary fact: the email (when the title is a name), else the step.
    @ViewBuilder
    private var secondaryLine: some View {
        HStack(spacing: 5) {
            if lead.hasName, let email = lead.email, !email.isEmpty {
                Text(email).lineLimit(1)
            } else if shown.contains("current_step"), let step = progress?.currentStep, !step.isEmpty {
                Text(step).lineLimit(1)
            } else if shown.contains("company"), let company = lead.company, !company.isEmpty {
                Text(company).lineLimit(1)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    /// Current step + compact engagement counters, only what's non-zero.
    @ViewBuilder
    private var engagementLine: some View {
        if let progress {
            HStack(spacing: 8) {
                if shown.contains("current_step"), lead.hasName, lead.email?.isEmpty == false, let step = progress.currentStep, !step.isEmpty {
                    Label(step, systemImage: "arrow.turn.down.right")
                        .labelStyle(.titleAndIcon)
                        .lineLimit(1)
                }
                if shown.contains("opened") { counter("envelope.open.fill", progress.opened, .indigo) }
                if shown.contains("clicked") { counter("cursorarrow.click", progress.clicked, .amber) }
                if shown.contains("replied") { counter("arrowshape.turn.up.left.fill", progress.replied, .emerald) }
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private func counter(_ symbol: String, _ value: Int?, _ tone: Tone) -> some View {
        if let value, value > 0 {
            HStack(spacing: 2) {
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
                Text("\(value)").monospacedDigit()
            }
            .foregroundStyle(tone.color)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if let progress {
            VStack(alignment: .trailing, spacing: 4) {
                if shown.contains("progress") {
                    StatusPill(
                        text: extra?.statusLabel ?? ContactLeadCriteria.statusLabel(progress.status ?? "pending"),
                        tone: extra?.statusTone ?? ContactLeadCriteria.statusTone(progress.status),
                        pulsing: progress.status == "active" && extra?.progress?.hold == nil
                    )
                }
                if shown.contains("last_activity"), let last = progress.lastActivityAt {
                    Text(WFormat.relative(last))
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

// MARK: - Selection bar

/// Floating bottom-center bar for multi-selected leads: a count plus bulk edit
/// (membership/subscription) and remove-from-campaign.
struct CampaignLeadSelectionBar: View {
    let count: Int
    /// Every match of a search, resolved when an action runs.
    var approximate = false
    var canEdit = true
    var canHold = false
    let onEdit: () -> Void
    let onRemove: () -> Void
    var onPause: () -> Void = {}
    var onResume: () -> Void = {}
    /// The shared selection actions (verify, research, Apollo, CRM, segment) behind a More menu; empty hides it.
    var actions: [ContactBulkMenuAction] = []

    var body: some View {
        HStack(spacing: 2) {
            ViewThatFits(in: .horizontal) {
                countLabel(showsWord: true)
                countLabel(showsWord: false)
            }
            .layoutPriority(1)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(approximate ? "About " : "")\(count) selected")
            Spacer(minLength: 4)
            if canHold {
                Menu {
                    Button("Pause sending", systemImage: "pause.circle", action: onPause)
                    Button("Resume sending", systemImage: "play.circle", action: onResume)
                    if approximate || count > CampaignLeadHoldTarget.bulkMax {
                        Text("Takes up to \(CampaignLeadHoldTarget.bulkMax) ticked leads.")
                    }
                } label: {
                    icon("pause.circle", tint: WTheme.ink)
                }
                .disabled(count == 0)
                .accessibilityLabel("Pause or resume sending")
            }
            if canEdit {
                Button(action: onEdit) {
                    ViewThatFits(in: .horizontal) {
                        Label("Edit", systemImage: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 15, weight: .semibold))
                            .padding(.horizontal, 10)
                    }
                    .foregroundStyle(.white)
                    .frame(minHeight: 32)
                    .background(WTheme.accent, in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(count == 0)
                .accessibilityLabel("Edit selected leads")
                Button(role: .destructive, action: onRemove) {
                    icon("person.badge.minus", tint: WTheme.negative)
                }
                .buttonStyle(.plain)
                .disabled(count == 0)
                .accessibilityLabel("Remove from campaign")
            }
            if !actions.isEmpty {
                Menu {
                    ForEach(actions) { item in
                        Button(item.title, systemImage: item.symbol, role: item.destructive ? .destructive : nil, action: item.perform)
                    }
                } label: {
                    icon("ellipsis", tint: WTheme.ink)
                }
                .disabled(count == 0)
                .accessibilityLabel("More actions")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 2)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color(.separator).opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
        .padding(.horizontal, 16)
    }

    private func countLabel(showsWord: Bool) -> some View {
        HStack(spacing: 8) {
            Text("\(approximate ? "~" : "")\(count.formatted())")
                .font(.subheadline.weight(.bold))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .frame(minWidth: 26, minHeight: 26)
                .background(WTheme.accent, in: Capsule())
                .contentTransition(.numericText())
            if showsWord {
                Text("selected")
                    .font(.subheadline)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize()
    }

    /// A 32pt tinted circle inside a 44pt hit area.
    private func icon(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 32, height: 32)
            .background(Color(.tertiarySystemFill), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

// MARK: - Lead detail

/// Pushed per-lead detail scoped to this campaign: a sky hero with the lead's
/// status, the engagement funnel, current step + last activity, and actions to
/// open the full contact profile or remove the lead from the campaign.
struct CampaignLeadDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let campaignID: String
    var campaignName = "this campaign"
    let lead: CampaignLead
    let store: CampaignLeadsStore
    /// The member's chosen lead columns, listed in full here whatever fits on the row.
    var columns: [String] = CampaignLeadViewStore.defaults

    /// The removal under review, frozen for this lead, member and access.
    @State private var removeTarget: CampaignLeadTarget?
    /// A shared action under review for this one lead.
    @State private var selectionSheet: ContactSelectionSheetItem?
    @State private var replyTarget: ExternalReplyTarget?
    @State private var removed = false
    @State private var outdated = false

    /// Track the live store copy so the status pill / funnel update on the
    /// realtime reload, falling back to the pushed snapshot if the lead scrolls
    /// out of the loaded page window.
    private var live: CampaignLead { store.leads.first { $0.id == lead.id } ?? lead }
    private var progress: CampaignLeadProgress? { live.progress }
    private var canManage: Bool { env.session.canAct(.manageContacts) }
    private var presenceKey: String { "contact:\(lead.id)" }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                hero
                    .frame(maxWidth: .infinity, alignment: .leading)
                sheet
            }
        }
        .background(alignment: .top) { AirSkyWash().ignoresSafeArea(edges: .top) }
        .scrollContentBackground(.hidden)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .presenceResource(presenceKey)
        .sheet(item: $removeTarget, onDismiss: { if removed { dismiss() } }) { target in
            CampaignLeadRemoveSheet(target: target) { accepted in
                if accepted { removed = true }
                await store.load(env.api, campaignID: campaignID)
            }
        }
        .sheet(item: $selectionSheet) { item in
            ContactSelectionActionSheet(item: item) { _ in await store.load(env.api, campaignID: campaignID) }
        }
        .sheet(item: $replyTarget, onDismiss: { if outdated { dismiss() } }) { target in
            ExternalReplySheet(target: target) {
                await store.load(env.api, campaignID: campaignID)
                // The reload holds the first page of the current filter; a lead outside it would show its old state here.
                outdated = !store.leads.contains { $0.id == lead.id }
            }
        }
        .onChange(of: env.session.shellIdentity) { removeTarget = nil; selectionSheet = nil }
    }

    // MARK: Hero

    private var hero: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 14) {
                WAvatar(name: live.displayName, seed: lead.id, size: 60, onSky: true)
                    .shadow(color: Color(hex: 0x0C4A6E).opacity(0.28), radius: 10, y: 4)
                VStack(alignment: .leading, spacing: 3) {
                    Text(live.displayName)
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    if live.hasName, let email = live.email, !email.isEmpty {
                        Text(email)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }
                    if let company = live.company, !company.isEmpty {
                        Text(company)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
            }
            if let progress {
                let extra = store.extra(lead.id)
                HStack(spacing: 8) {
                    StatusPill(
                        text: extra?.statusLabel ?? ContactLeadCriteria.statusLabel(progress.status ?? "pending"),
                        tone: extra?.statusTone ?? ContactLeadCriteria.statusTone(progress.status),
                        pulsing: progress.status == "active" && extra?.progress?.hold == nil
                    )
                    if let extra, live.email?.isEmpty == false {
                        ContactVerificationBadge(state: extra.verification, showsLabel: true)
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.white.opacity(0.9), in: Capsule())
                    }
                }
                if progress.status == "skipped" {
                    Text("This campaign skips leads on their email provider")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.72))
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 18)
    }

    // MARK: Sheet

    private var sheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            funnelSection
            Divider().padding(.horizontal, 20)
            detailRows
            Divider().padding(.horizontal, 20)
            CampaignLeadHoldSection(campaignID: campaignID, contactID: lead.id)
            Divider().padding(.horizontal, 20)
            actions
        }
        .padding(.top, 18)
        .padding(.bottom, 40)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26, style: .continuous)
                .fill(Color(.systemBackground))
                .ignoresSafeArea(edges: .bottom)
                .shadow(color: .black.opacity(0.12), radius: 18, y: -4)
        )
    }

    @ViewBuilder
    private var funnelSection: some View {
        if let progress {
            VStack(alignment: .leading, spacing: 10) {
                EyebrowLabel("Engagement")
                    .padding(.horizontal, 20)
                HStack(spacing: 10) {
                    ForEach(Array(progress.funnel.enumerated()), id: \.offset) { _, item in
                        funnelStat(item.label, item.value, item.tone)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func funnelStat(_ label: String, _ value: Int, _ tone: Tone) -> some View {
        VStack(spacing: 4) {
            Text(WFormat.compact(value))
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(value > 0 ? tone.color : Color.secondary)
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(tone.background.opacity(value > 0 ? 1 : 0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private var detailRows: some View {
        VStack(spacing: 0) {
            if let step = progress?.currentStep, !step.isEmpty {
                infoRow(icon: "arrow.turn.down.right", tone: .indigo, title: "Current step", value: step)
            }
            if let last = progress?.lastActivityAt {
                infoRow(icon: "clock.fill", tone: .sky, title: "Last activity", value: last.formatted(.relative(presentation: .named)))
            }
            infoRow(
                icon: live.subscribed == false ? "bell.slash.fill" : "checkmark.seal.fill",
                tone: live.subscribed == false ? .slate : .emerald,
                title: "Subscription",
                value: live.subscribed == false ? "Unsubscribed" : "Subscribed"
            )
            if let added = live.createdAt {
                infoRow(icon: "calendar", tone: .slate, title: "Added", value: added.formatted(date: .abbreviated, time: .omitted))
            }
            if progress?.status == "failed", let reason = progress?.failureReason, !reason.isEmpty {
                infoRow(icon: "exclamationmark.triangle.fill", tone: .rose, title: "Last send failed", value: reason)
            }
            ForEach(fieldColumns, id: \.self) { id in
                if let value = CampaignLeadColumn.value(id, live) {
                    infoRow(icon: CampaignLeadColumn.symbol(id), tone: .slate, title: CampaignLeadViewStore.label(id), value: value)
                }
            }
        }
        .padding(.vertical, 6)
    }

    /// Chosen columns this page does not already show above, in the saved order.
    private var fieldColumns: [String] {
        let above: Set<String> = ["name", "progress", "opened", "clicked", "replied", "current_step", "last_activity", "created_at"]
        return columns.filter { !above.contains($0) }
    }

    private func infoRow(icon: String, tone: Tone, title: String, value: String) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: icon, tone: tone, size: 34)
            Text(title)
                .font(.subheadline.weight(.medium))
            Spacer(minLength: 8)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var actions: some View {
        VStack(spacing: 0) {
            replyAction
            if env.session.can(.viewContacts) {
                NavigationLink {
                    ContactDetailView(contact: Contact(seed: live))
                } label: {
                    actionRow(icon: "person.crop.circle", tone: .sky, title: "Open full contact", showsChevron: true)
                }
                .buttonStyle(.plain)
            }
            if env.session.can(.viewContacts), CampaignAccess(session: env.session).readExtras {
                NavigationLink {
                    CampaignLeadCopiesView(campaignID: campaignID, contactID: lead.id)
                } label: {
                    actionRow(icon: "person.2.badge.plus", tone: .indigo, title: "CC contacts", showsChevron: true)
                }
                .buttonStyle(.plain)
            }
            if CampaignReviewAccess(session: env.session).readLeads {
                NavigationLink {
                    CampaignLeadReview(campaignID: campaignID, contactID: lead.id)
                } label: {
                    actionRow(icon: "checklist", tone: .sky, title: "Review emails", showsChevron: true)
                }
                .buttonStyle(.plain)
            }
            if canManage || ContactSelectionAccess(session: env.session).push {
                Menu {
                    if canManage {
                        Button("Verify address", systemImage: "checkmark.seal") { openSingle(.verify) }
                        Button("Mark deliverable", systemImage: "checkmark.circle") { openSingle(.markDeliverable) }
                        Button("Mark undeliverable", systemImage: "xmark.octagon") { openSingle(.markUndeliverable) }
                        Button("Add to segment", systemImage: "person.2.badge.plus") { openSingle(.segment) }
                    }
                    if ContactSelectionAccess(session: env.session).push {
                        Button("Push to CRM", systemImage: "arrow.up.right.circle") { openSingle(.push) }
                    }
                } label: {
                    actionRow(icon: "ellipsis.circle", tone: .slate, title: "More actions", showsChevron: true)
                }
                .buttonStyle(.plain)
            }
            if canManage {
                Button(role: .destructive) {
                    removeTarget = CampaignLeadTarget.single(live, campaignID: campaignID, campaignName: campaignName, session: env.session)
                } label: {
                    actionRow(icon: "person.badge.minus", tone: .rose, title: "Remove from campaign", destructive: true)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 4)
    }

    /// Mark as replied, or the saved reply for anyone who can read the lead.
    @ViewBuilder
    private var replyAction: some View {
        let reply = progress?.externalReply
        if reply != nil || CampaignAccess(session: env.session).markReplied {
            Button {
                replyTarget = ExternalReplyTarget(
                    campaignID: campaignID, campaignName: campaignName, contactIDs: [lead.id], name: live.displayName,
                    reply: reply, session: env.session)
            } label: {
                actionRow(icon: reply == nil ? "arrowshape.turn.up.left" : "checkmark", tone: .emerald,
                          title: reply?.label ?? "Mark as replied", showsChevron: true)
            }
            .buttonStyle(.plain)
            .accessibilityHint(reply == nil ? "" : CampaignAccess(session: env.session).markReplied ? "View or undo" : "View details")
        }
    }

    /// This lead alone, frozen for the member and access on screen.
    private func openSingle(_ choice: ContactSelectionMenu.Action) {
        guard let grant = ContactSelectionGrant.single(id: lead.id, name: live.displayName, session: env.session,
                                                       campaignID: campaignID, campaignName: campaignName) else { return }
        selectionSheet = ContactSelectionSheetItem(action: choice, grant: grant)
    }

    private func actionRow(icon: String, tone: Tone, title: String, destructive: Bool = false, showsChevron: Bool = false) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: icon, tone: tone, size: 34)
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(destructive ? WTheme.negative : Color.primary)
            Spacer(minLength: 8)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }
}

// MARK: - Contact seed

extension Contact {
    /// A partial contact seeded from a lead row, so the full contact detail can
    /// push instantly and refresh itself from GET /contacts/:id.
    init(seed lead: CampaignLead) {
        self.init(
            id: lead.id,
            firstName: lead.firstName,
            lastName: lead.lastName,
            email: lead.email,
            company: lead.company,
            phone: lead.phone,
            customFields: lead.customFields,
            subscribed: lead.subscribed,
            campaigns: nil,
            categories: nil,
            campaignLead: nil,
            updatedAt: lead.updatedAt,
            createdAt: lead.createdAt,
            mailHost: lead.mailHost,
            engagement: nil,
            suppression: nil
        )
    }
}

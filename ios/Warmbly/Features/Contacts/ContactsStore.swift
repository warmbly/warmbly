import SwiftUI

/// Server-backed browse scope for contacts, mirroring the campaigns browser:
/// each scope maps to POST /contacts/search filter fields, so every scope pages
/// server-side with a correct `pagination.total`. Categories are the "folders".
enum ContactBrowseScope: Equatable, Hashable {
    case all
    case subscribed
    case unsubscribed
    case inCampaign
    case notContacted
    case category(id: String, label: String)

    var title: String {
        switch self {
        case .all: "All contacts"
        case .subscribed: "Subscribed"
        case .unsubscribed: "Unsubscribed"
        case .inCampaign: "In a campaign"
        case .notContacted: "Not contacted"
        case let .category(_, label): label
        }
    }

    var categoryID: String? {
        if case let .category(id, _) = self { return id }
        return nil
    }

    /// Falls back to All when a subscription or campaign-count filter answers the scope's question; a category scope ANDs with any criteria.
    func reconciled(with filters: ContactAdvancedFilters) -> ContactBrowseScope {
        switch self {
        case .subscribed, .unsubscribed:
            return filters.subscribed == nil ? self : .all
        case .inCampaign:
            return filters.minCampaigns == nil && filters.maxCampaigns == nil ? self : .all
        case .notContacted:
            // Not in any campaign contradicts naming one.
            return filters.minCampaigns == nil && filters.maxCampaigns == nil && filters.campaignIDs.isEmpty ? self : .all
        case .all, .category:
            return self
        }
    }
}

/// Contacts browse store: POST /contacts/search with an opaque cursor and a
/// server-side scope, keeping stale rows visible during reloads and mirroring
/// the campaigns browser. `pagination.total` is the exact count for the current
/// scope + search; the `counts` block (first page) drives the drawer badges.
@MainActor
@Observable
final class ContactsStore {
    /// A segment every search of this store stays inside (a segment's member list); nil for the Contacts list.
    let fixedSegment: String?

    init(fixedSegment: String? = nil) {
        self.fixedSegment = fixedSegment
    }

    private(set) var contacts: [Contact] = []
    /// Exact count for the current scope + search (`pagination.total`).
    private(set) var totalCount: Int?
    /// Org-wide facet counts for the drawer, from the search `counts` block.
    private(set) var counts: ContactsCounts?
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

    var scope: ContactBrowseScope = .all
    var query = ""
    /// Advanced criteria from the filter sheet, layered on the scope + search.
    var filters = ContactAdvancedFilters()

    // Multi-select
    var selectionMode = false
    private(set) var selected: Set<String> = []
    /// Every contact the current search matches, not only the loaded page.
    private(set) var allMatching = false
    /// Rows unticked after choosing every match.
    private(set) var excluded: Set<String> = []
    /// The search "every match" was chosen under, so a later reload or edit cannot widen it.
    private var allMatchingFilters: ContactSearchBody?

    /// The member's saved row layout; nil keeps the standard row.
    private(set) var rowDetails: [ContactRowDetail]?
    /// Whether a layout or sort is saved for this member in this workspace.
    private(set) var viewCustomized = false
    /// The sort last read from or written to the saved view, so applying it does not write it back.
    private(set) var savedSort: ContactViewSort?
    private(set) var viewLoaded = false
    /// Saved columns this build cannot draw, written back untouched so the dashboard keeps them.
    private var unreadColumns: [String] = []
    /// Custom-field keys the layout chooser offers.
    private(set) var customFieldKeys: [String] = []

    /// Connected Apollo accounts the enrich action can use.
    private(set) var apolloConnections: [ContactIntegrationConnection] = []

    /// Campaigns for the bulk add/remove pickers (fetched lazily).
    private(set) var campaignOptions: [ContactMiniCampaign] = []

    private var generation = 0
    /// The encoded search the shown rows and total answer; nil until one loads.
    private var loadedKey: Data?

    private static func key(_ body: ContactSearchBody) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(body)
    }

    private static let isoDate = Date.ISO8601FormatStyle()

    var displayTotal: Int { counts?.total ?? totalCount ?? contacts.count }
    var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    var hasFilters: Bool { filters.isActive }
    /// Criteria that narrow the list; a sort alone narrows nothing.
    var isNarrowed: Bool { filters.activeCount > 0 }

    // MARK: Selection

    var selectedCount: Int {
        allMatching ? max(0, (totalCount ?? contacts.count) - excluded.count) : selected.count
    }

    var allLoadedSelected: Bool {
        if allMatching { return excluded.isEmpty }
        return !contacts.isEmpty && contacts.allSatisfy { selected.contains($0.id) }
    }

    /// Offered only when more match than are loaded and the rows and total on screen answer the current search, never a debounced or failed one.
    var canSelectAllMatching: Bool {
        !allMatching && showsCurrentSearch && totalCount != nil && (hasMore || (totalCount ?? 0) > contacts.count)
    }

    /// The loaded rows and `totalCount` came from the search the controls describe now.
    var showsCurrentSearch: Bool {
        guard let loadedKey else { return false }
        return loadedKey == Self.key(searchBody())
    }

    /// What a bulk action applies to: the frozen search for every match, else the ticked ids.
    var selection: ContactSelection {
        if allMatching {
            // Never widened to the live search: without the frozen one the selection is empty.
            guard let allMatchingFilters else { return ContactSelection(contacts: []) }
            return ContactSelection(all: true, filters: allMatchingFilters, exclude: excluded.isEmpty ? nil : excluded.sorted())
        }
        return ContactSelection(contacts: selected.sorted())
    }

    /// The selection as it is now, bound to who chose it, for a confirmation to act on later.
    func actionTarget(owner: WorkspaceOwner?) -> ContactActionTarget? {
        guard let owner, selectedCount > 0 else { return nil }
        let sel = selection
        guard sel.all == true ? sel.filters != nil : !sel.contacts.isEmpty else { return nil }
        return ContactActionTarget(owner: owner, selection: sel, count: selectedCount)
    }

    func isSelected(_ id: String) -> Bool { allMatching ? !excluded.contains(id) : selected.contains(id) }

    func toggleSelected(_ id: String) {
        if allMatching {
            if excluded.contains(id) { excluded.remove(id) } else { excluded.insert(id) }
        } else if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    /// Selects every match; false when the total on screen isn't this search's or exceeds what one server action resolves.
    @discardableResult
    func selectAllMatching() -> Bool {
        guard showsCurrentSearch, let total = totalCount, total <= ContactActionTarget.maxAllMatching else { return false }
        withAnimation(.snappy) {
            selectionMode = true
            allMatching = true
            excluded.removeAll()
            selected.removeAll()
            allMatchingFilters = searchBody()
        }
        return true
    }

    func enterSelection(with id: String? = nil) {
        withAnimation(.snappy) {
            selectionMode = true
            if let id { selected.insert(id) }
        }
    }

    func exitSelection() {
        withAnimation(.snappy) {
            selectionMode = false
            selected.removeAll()
            allMatching = false
            excluded.removeAll()
            allMatchingFilters = nil
        }
    }

    func selectAllLoaded() {
        withAnimation(.snappy) {
            if allLoadedSelected {
                selected.removeAll()
                allMatching = false
                excluded.removeAll()
                allMatchingFilters = nil
            } else if allMatching {
                excluded.removeAll()
            } else {
                selected.formUnion(contacts.map(\.id))
            }
        }
    }

    /// Adopts criteria from the sheet or a chip, so the scope never contradicts them.
    func applyFilters(_ next: ContactAdvancedFilters, campaignsAllowed: Bool) {
        var next = next.normalized(fixedCampaign: nil)
        if !campaignsAllowed {
            next.campaignIDs = []
            next.leadStatus = nil
            next.engagement = nil
        }
        let nextScope = scope.reconciled(with: next)
        if nextScope != scope { scope = nextScope }
        if next != filters { filters = next }
    }

    // MARK: Drawer counts

    func verificationCount(_ status: ContactVerification) -> Int? { counts?.verification?.count(status) }

    var allCount: Int { counts?.total ?? 0 }
    var subscribedCount: Int { counts?.subscribed ?? 0 }
    var unsubscribedCount: Int { counts?.unsubscribed ?? 0 }
    var inCampaignCount: Int { counts?.inCampaign ?? 0 }
    var notContactedCount: Int { counts?.notContacted ?? 0 }

    func categoryCount(_ id: String) -> Int {
        counts?.categories.first { $0.categoryID == id }?.count ?? 0
    }

    // MARK: Loading

    /// The search the controls describe now, in wire terms.
    func searchBody() -> ContactSearchBody {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        var body = ContactSearchBody(query: trimmed.isEmpty ? nil : trimmed)

        switch scope {
        case .all: break
        case .subscribed: body.subscribed = true
        case .unsubscribed: body.subscribed = false
        case .inCampaign: body.minCampaigns = 1
        case .notContacted: body.maxCampaigns = 0
        case let .category(id, _): body.categoryIDs = [id]
        }

        // Advanced criteria layer on top of the scope; `reconciledScope` keeps the two from contradicting.
        filters.apply(to: &body, fixedCampaign: nil)
        // Added after the criteria, so clearing filters never drops the fixed segment.
        if let fixedSegment { body.segmentIDs = Set(body.segmentIDs ?? []).union([fixedSegment]).sorted() }
        return body
    }

    /// A refusal that means this member can no longer read the list, so nothing from it may stay on screen.
    static func lostAccess(_ error: Error) -> Bool {
        switch error as? APIError {
        case .unauthorized?: return true
        case let .server(status, _)?: return status == 403 || status == 404
        default: return false
        }
    }

    func load(_ api: APIClient) async {
        generation += 1
        let gen = generation
        let body = searchBody()
        let key = Self.key(body)
        isLoading = true
        loadMoreFailed = false
        if !hasLoaded { errorMessage = nil }
        do {
            let page: ContactSearchPage = try await api.post(
                "contacts/search",
                body: body,
                query: ["limit": "50"]
            )
            guard gen == generation else { return }
            loadedKey = key
            withAnimation(.snappy) {
                contacts = page.data
                totalCount = (page.pagination?.total).map(Int.init)
                // counts ride the first page; hold the last good block otherwise.
                if let fresh = page.counts { counts = fresh }
                nextCursor = page.pagination?.nextCursor
                hasMore = page.pagination?.hasMore ?? false
            }
            errorMessage = nil
            reloadError = nil
            hasLoaded = true
            isLoading = false
        } catch {
            guard gen == generation else { return }
            isLoading = false
            if Self.lostAccess(error) {
                // Rows, totals and a frozen select-all from before the refusal are no longer this member's to see.
                clearRows()
                errorMessage = error.localizedDescription
                return
            }
            if !hasLoaded || contacts.isEmpty {
                errorMessage = error.localizedDescription
            } else {
                // The rows on screen answer an earlier search; say so instead of passing them off as this one.
                reloadError = error.localizedDescription
            }
        }
    }

    func loadMore(_ api: APIClient) async {
        guard hasMore, !isLoadingMore, let cursor = nextCursor, showsCurrentSearch else { return }
        let gen = generation
        let body = searchBody()
        isLoadingMore = true
        loadMoreFailed = false
        defer { isLoadingMore = false }
        do {
            let page: ContactSearchPage = try await api.post(
                "contacts/search",
                body: body,
                query: ["limit": "50", "cursor": cursor]
            )
            // A page for another search, or one that arrives after a reload, never joins this list.
            guard gen == generation, cursor == nextCursor, Self.key(body) == loadedKey else { return }
            let have = Set(contacts.map(\.id))
            var seen = have
            let fresh = page.data.filter { seen.insert($0.id).inserted }
            withAnimation(.snappy) {
                contacts.append(contentsOf: fresh)
                nextCursor = page.pagination?.nextCursor
                hasMore = page.pagination?.hasMore ?? false
            }
        } catch {
            guard gen == generation else { return }
            if Self.lostAccess(error) {
                clearRows()
                errorMessage = error.localizedDescription
            } else {
                // Keep the rows; the footer offers the page again.
                loadMoreFailed = true
            }
        }
    }

    /// Drops every row and anything chosen from them.
    private func clearRows() {
        withAnimation(.snappy) {
            contacts = []
            totalCount = nil
            counts = nil
            nextCursor = nil
            hasMore = false
        }
        loadedKey = nil
        reloadError = nil
        hasLoaded = false
        exitSelection()
    }

    // MARK: Mutations

    /// POST /contacts takes an ARRAY of AddContact; email is required. An address the workspace holds is updated, not duplicated.
    func create(_ api: APIClient, body: ContactCreateBody) async throws -> Contact {
        let created: [Contact] = try await api.post(
            "contacts",
            body: [body],
            idempotent: true
        )
        guard let contact = created.first else {
            throw APIError.decoding(URLError(.cannotParseResponse))
        }
        await absorb(created, api: api)
        return contact
    }

    /// POST /contacts with MANY at once. Returns what the server answered; the list is reconciled, not prepended.
    @discardableResult
    func createMany(_ api: APIClient, bodies: [ContactCreateBody]) async throws -> [Contact] {
        guard !bodies.isEmpty else { return [] }
        let created: [Contact] = try await api.post("contacts", body: bodies, idempotent: true)
        await absorb(created, api: api)
        return created
    }

    /// Updates shown rows in place, then reloads, so an upserted address never shows twice and counts come from the server.
    func absorb(_ created: [Contact], api: APIClient) async {
        for contact in created { apply(contact) }
        guard hasLoaded || !contacts.isEmpty else { return }
        await load(api)
    }

    func delete(_ api: APIClient, id: String) async throws {
        let _: EmptyBody = try await api.delete("contacts/\(id)")
        withAnimation(.snappy) {
            contacts.removeAll { $0.id == id }
            if let total = totalCount, total > 0 { totalCount = total - 1 }
            bumpCounts(created: false)
        }
    }

    /// Fold an edited contact back into the visible list so the row updates
    /// without waiting for the realtime pulse.
    func apply(_ updated: Contact) {
        guard let index = contacts.firstIndex(where: { $0.id == updated.id }) else { return }
        var merged = updated
        // Only search rows carry outreach; keep the row's when the edit has none.
        merged.outreach = updated.outreach ?? contacts[index].outreach
        withAnimation(.snappy) { contacts[index] = merged }
    }

    /// Drop a row that was deleted elsewhere (e.g. from the detail screen).
    func remove(id: String) {
        withAnimation(.snappy) {
            contacts.removeAll { $0.id == id }
            if let total = totalCount, total > 0 { totalCount = total - 1 }
            bumpCounts(created: false)
        }
    }

    /// Subscribe or unsubscribe one contact, shown at once and put back if the
    /// server refuses.
    func setSubscribed(_ api: APIClient, id: String, _ subscribed: Bool) async throws {
        guard let index = contacts.firstIndex(where: { $0.id == id }) else { return }
        let previous = contacts[index]
        withAnimation(.snappy) { contacts[index].subscribed = subscribed }
        do {
            let updated: [Contact] = try await api.patch("contacts", body: ContactBulkEditBody(contacts: [id], subscribe: subscribed))
            if let fresh = updated.first(where: { $0.id == id }) { apply(fresh) }
        } catch {
            if let back = contacts.firstIndex(where: { $0.id == id }) {
                withAnimation(.snappy) { contacts[back] = previous }
            }
            throw error
        }
    }

    // MARK: Bulk

    /// Campaigns for the bulk add/remove pickers (id + name), fetched once.
    func loadCampaignOptions(_ api: APIClient) async {
        guard campaignOptions.isEmpty else { return }
        if let all = await ContactCampaignOptions.loadAll(api) { campaignOptions = all }
    }

    /// Bulk DELETE /contacts by selection so "every match" reaches past the page; returns the removed loaded ids.
    @discardableResult
    func bulkDelete(_ api: APIClient, selection: ContactSelection) async throws -> Set<String> {
        let _: EmptyBody = try await api.delete("contacts", body: selection)
        let removed: Set<String>
        if selection.all == true {
            let kept = Set(selection.exclude ?? [])
            removed = Set(contacts.map(\.id)).subtracting(kept)
        } else {
            removed = Set(selection.contacts)
        }
        withAnimation(.snappy) {
            contacts.removeAll { removed.contains($0.id) }
            if let total = totalCount, selection.all != true { totalCount = max(0, total - removed.count) }
        }
        return removed
    }

    // MARK: Integrations

    /// Apollo accounts for enrich; reading needs an integrations role, and members without one never see the action, so a refusal is quiet.
    func loadApolloConnections(_ api: APIClient) async {
        guard let answer: ContactIntegrationConnections = try? await api.get("integrations/connections") else { return }
        apolloConnections = (answer.connections ?? []).filter { $0.provider == "apollo" && $0.usable }
    }

    static func apolloEnrichPath(_ connectionID: String) -> String { "integrations/apollo/\(connectionID)/enrichments" }

    /// The exact bytes an Apollo run request carries for a selection, so a retry can be recognised as the same one.
    static func apolloEnrichBody(overwrite: Bool, selection: ContactSelection) throws -> Data {
        try ConnectorCharge.encode(ContactApolloEnrichBody(selection: selection, overwrite: overwrite))
    }

    /// The tap a review drawn now stands for, against the attempt this connection shares with the integrations directory.
    static func apolloEnrichDispatch(connectionID: String, overwrite: Bool, selection: ContactSelection,
                                     owner: WorkspaceOwner?) -> KeptAttempt.Dispatch? {
        let path = Self.apolloEnrichPath(connectionID)
        guard let body = try? Self.apolloEnrichBody(overwrite: overwrite, selection: selection) else { return nil }
        return ConnectorCharge.at(path).dispatch(path, body: body, owner: owner)
    }

    /// Queues the reviewed Apollo run (server cap 5,000, answers 202); a success without this connection's run id leaves the attempt open.
    static func startApolloEnrichment(_ api: APIClient, _ tap: KeptAttempt.Dispatch, connectionID: String,
                                      preflight: @MainActor () async throws -> Void) async throws -> ContactApolloRun {
        let path = Self.apolloEnrichPath(connectionID)
        let owner = WorkspaceContext.owner
        let answer = try await ConnectorCharge.at(path).send(api, tap, accept: { ConnectorAnswer.apolloRun($0, connectionID: connectionID, owner: owner) != nil },
                                                             preflight: preflight)
        guard let run = ConnectorAnswer.apolloRun(answer, connectionID: connectionID, owner: owner) else {
            throw WorkspaceIssue("Apollo's answer couldn't be read. Check Recent runs before starting again.")
        }
        return run
    }

    // MARK: Saved view

    /// Reads the member's saved layout and applies its sort. Returns true when the sort changed.
    @discardableResult
    func loadView(_ api: APIClient) async -> Bool {
        let epoch = viewEpoch
        async let keys: WorkspaceValue? = try? await api.get("contacts/custom-fields")
        guard let envelope: ContactViewEnvelope = try? await api.get("me/views/contacts") else {
            let fresh = await keys
            guard epoch == viewEpoch else { return false }
            customFieldKeys = fresh?.record.strings("data") ?? customFieldKeys
            return false
        }
        let fresh = await keys
        // A read from the workspace left behind never lands in this one.
        guard epoch == viewEpoch else { return false }
        customFieldKeys = fresh?.record.strings("data") ?? customFieldKeys
        let prefs = envelope.preferences
        let saved = (prefs?.columns ?? []).compactMap(ContactRowDetail.init(columnID:))
        rowDetails = (prefs?.columns ?? []).isEmpty ? nil : saved
        unreadColumns = (prefs?.columns ?? []).filter { $0 != "name" && ContactRowDetail(columnID: $0) == nil }
        savedSort = prefs?.sort.flatMap { $0.by.isEmpty ? nil : $0 }
        viewCustomized = !(prefs?.columns ?? []).isEmpty || savedSort != nil
        viewLoaded = true
        guard let sort = savedSort, sort != filters.wireSort else { return false }
        var next = filters
        guard next.applyWire(sort) else { return false }
        filters = next
        return true
    }

    /// Saved-view writes run one after another, so a sort save and a layout save never cross.
    private var viewWrite: Task<Void, Never>?
    /// Bumped on a workspace switch, so a read or write from the last one changes nothing here.
    private var viewEpoch = 0

    private func serializedViewWrite(_ work: @escaping @MainActor (Int) async throws -> Void) async throws {
        let previous = viewWrite
        let epoch = viewEpoch
        let task = Task { @MainActor in
            await previous?.value
            // Queued before a workspace switch: it must not reach the workspace opened since.
            guard epoch == self.viewEpoch else { throw WorkspaceIssue("The workspace changed, so nothing was saved.") }
            try await work(epoch)
        }
        viewWrite = Task { _ = try? await task.value }
        try await task.value
    }

    /// The current sort, in the search's terms.
    var wireSort: ContactViewSort { filters.wireSort }

    /// Saves only the sort; the saved columns stay as they are.
    func saveSort(_ api: APIClient) async {
        try? await serializedViewWrite { [self] epoch in
            // Read when its turn comes, so the latest sort wins and an earlier write is not repeated.
            let sort = wireSort
            guard viewLoaded, sort != savedSort else { return }
            let isDefault = sort == ContactViewSort(by: ContactSort.createdAt.rawValue, reverse: false)
            if isDefault, savedSort == nil { return }
            let body = ContactViewUpdate(sort: isDefault ? ContactViewSort(by: "", reverse: false) : sort)
            let saved: WorkspaceValue? = try? await api.put("me/views/contacts", body: body)
            guard saved != nil, epoch == viewEpoch else { return }
            savedSort = isDefault ? nil : sort
            viewCustomized = rowDetails != nil || savedSort != nil
        }
    }

    /// Saves only the row layout, name first as the dashboard does, keeping saved columns this build can't draw.
    func saveRowDetails(_ api: APIClient, _ details: [ContactRowDetail]) async throws {
        try await serializedViewWrite { [self] epoch in
            let _: WorkspaceValue = try await api.put("me/views/contacts", body: ContactViewUpdate(columns: ["name"] + details.map(\.columnID) + unreadColumns))
            guard epoch == viewEpoch else { return }
            rowDetails = details
            viewCustomized = true
        }
    }

    /// Forgets the saved layout and sort for this member in this workspace.
    func resetView(_ api: APIClient) async throws {
        let epoch = viewEpoch
        try await serializedViewWrite { _ in
            let _: WorkspaceValue = try await api.delete("me/views/contacts")
        }
        guard epoch == viewEpoch else { return }
        rowDetails = nil
        unreadColumns = []
        savedSort = nil
        viewCustomized = false
        filters.sortBy = .createdAt
        filters.customSort = nil
        filters.reverse = false
    }

    /// A workspace switch: nothing saved in the last one applies here.
    func resetForWorkspace() {
        generation += 1
        viewEpoch += 1
        loadedKey = nil
        totalCount = nil
        contacts = []
        counts = nil
        nextCursor = nil
        hasMore = false
        hasLoaded = false
        reloadError = nil
        loadMoreFailed = false
        errorMessage = nil
        rowDetails = nil
        unreadColumns = []
        savedSort = nil
        viewCustomized = false
        viewLoaded = false
        customFieldKeys = []
        apolloConnections = []
        campaignOptions = []
        filters = ContactAdvancedFilters()
        scope = .all
        exitSelection()
    }

    /// Optimistically nudge the drawer's total so the badge moves immediately;
    /// the next realtime reload reconciles every facet exactly. A new contact
    /// is subscribed and campaign-less by default, so it also lifts those.
    private func bumpCounts(created: Bool) {
        guard var c = counts else { return }
        if created {
            c.total += 1
            c.subscribed += 1
            c.notContacted += 1
        } else {
            c.total = max(0, c.total - 1)
        }
        counts = c
    }
}

// MARK: - Categories

/// The category list is not a standalone endpoint; it rides GET /auth/me.
/// The shared `User.categories` uses `name`, but the wire key is `title`, so
/// this refetches with the correct model.
@MainActor
@Observable
final class ContactCategoryStore {
    private(set) var categories: [ContactCategory] = []
    private(set) var isLoading = false

    func load(_ api: APIClient) async {
        isLoading = true
        defer { isLoading = false }
        if let me: ContactsMePayload = try? await api.get("auth/me") {
            let next = (me.categories ?? []).sorted {
                ($0.position ?? 0, $0.title ?? "") < ($1.position ?? 0, $1.title ?? "")
            }
            withAnimation(.snappy) { categories = next }
        }
    }
}

// MARK: - Lead status presentation

/// campaign_lead.status -> label + tone, mirroring the web leads pills.
enum ContactLeadStatus {
    static func label(_ status: String?) -> String {
        guard let status, !status.isEmpty else { return "–" }
        return ContactLeadCriteria.statusLabel(status)
    }

    static func tone(_ status: String?) -> Tone { ContactLeadCriteria.statusTone(status) }

    static func isLive(_ status: String?) -> Bool { status == "active" }
}

// MARK: - Category color parsing

enum ContactColor {
    /// Parses a `#rrggbb` hex string into a Color; falls back to a seeded tint.
    static func dot(_ hex: String?, seed: String) -> Color {
        if var raw = hex?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if raw.hasPrefix("#") { raw.removeFirst() }
            if raw.count == 6, let value = UInt32(raw, radix: 16) {
                return Color(hex: value)
            }
        }
        return WTheme.avatarColor(for: seed)
    }
}

// MARK: - Campaign picker options

/// Every visible campaign, following GET /campaigns' cursor (100 per page); nil if the first page fails, partial if a later one does.
enum ContactCampaignOptions {
    /// Bounds a runaway cursor; far past any real workspace.
    static let maxPages = 100

    static func loadAll(_ api: APIClient) async -> [ContactMiniCampaign]? {
        var all: [ContactMiniCampaign] = []
        var seen = Set<String>()
        var cursor: String?
        for page in 0..<maxPages {
            var query = ["limit": "100"]
            if let cursor { query["cursor"] = cursor }
            guard let answer: ListResponse<ContactMiniCampaign> = try? await api.get("campaigns", query: query) else {
                return page == 0 ? nil : all
            }
            for campaign in answer.data where seen.insert(campaign.id).inserted { all.append(campaign) }
            guard answer.pagination?.hasMore == true, let next = answer.pagination?.nextCursor, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return all
    }
}

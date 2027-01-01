import SwiftUI

/// Server-backed browse scope: status buckets map to the list endpoint's
/// `status` param, folders to `folder`. Every scope pages server-side, so
/// infinite scroll and result totals are correct in all of them.
enum CampaignListScope: Equatable, Hashable {
    case all
    case running
    case paused
    case draft
    case finished
    case folder(id: String, label: String)

    var statusParam: String? {
        switch self {
        case .running: "active"
        case .paused: "paused"
        case .draft: "draft"
        case .finished: "completed"
        case .all, .folder: nil
        }
    }

    var folderParam: String? {
        if case let .folder(id, _) = self { return id }
        return nil
    }

    var title: String {
        switch self {
        case .all: "All campaigns"
        case .running: "Sending"
        case .paused: "Paused"
        case .draft: "Drafts"
        case .finished: "Finished"
        case let .folder(_, label): label
        }
    }
}

/// How a failed campaign read leaves what is on screen.
enum CampaignReadFailure {
    /// Offline, timed out, throttled or a server fault: what is shown stays, and a retry may work.
    case transient
    /// Refused, gone, or read for another sign-in or workspace: what is shown is no longer this member's.
    case revoked
    /// Cancelled; whoever cancelled it owns the screen now.
    case silent

    static func classify(_ error: Error) -> CampaignReadFailure {
        switch error {
        case is CancellationError:
            return .silent
        case is RequestScopeError:
            return .revoked
        case let failure as APIError:
            switch failure {
            case .network, .rateLimited, .decoding: return .transient
            case let .server(status, _): return status >= 500 || status == 408 ? .transient : .revoked
            case .unauthorized, .notConfigured: return .revoked
            }
        case is URLError:
            return .transient
        default:
            return .revoked
        }
    }
}

/// What a list was read for. Rows, cursors and row metrics never cross from one key to another.
struct CampaignListKey: Equatable {
    /// Member, workspace, role, grants and scope (`SessionStore.shellIdentity`).
    let shell: String
    let owner: WorkspaceOwner?
    let query: String
    /// The scope as the server reads it, so a folder rename keeps the rows.
    let status: String?
    let folder: String?
}

/// What the list may read beside the rows, from `CampaignAccess`.
struct CampaignListReads: Equatable {
    /// `GET /analytics/campaigns/compare` needs view_analytics (scope-aware).
    var stats: Bool
    /// The lead counts come from `POST /contacts/search`, which needs view_contacts and full access.
    var progress: Bool

    @MainActor init(_ access: CampaignAccess) {
        stats = access.readAnalytics
        progress = access.readLeads
    }
}

@MainActor
@Observable
final class CampaignsStore {
    private(set) var campaigns: [Campaign] = []
    /// Sent/opened/replied per campaign id from the compare endpoint; absent means unknown, never zero.
    private(set) var rowStats: [String: CampaignRowStats] = [:]
    /// Per-status lead totals per campaign id, for the row's progress bar; absent means unknown.
    private(set) var progress: [String: CampaignLeadCounts] = [:]
    var sort: CampaignSort = CampaignSort(rawValue: UserDefaults.standard.string(forKey: "campaigns.sort") ?? "") ?? .newest {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "campaigns.sort") }
    }
    /// Count matching the current scope + search (`pagination.total`).
    private(set) var totalCount: Int?
    /// Drawer counts from `GET /campaigns-overview`.
    private(set) var overview: CampaignsOverview?
    private(set) var nextCursor: String?
    private(set) var hasMore = false
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var errorMessage: String?
    /// The last further page failed; the rows shown are still current and a retry may work.
    private(set) var moreError: String?
    private(set) var hasLoaded = false

    var query = ""
    var scope: CampaignListScope = .all
    /// Row-level pause failures (cooldown, plan gate).
    var actionError: String?
    /// Campaigns with a start, pause or delete on the wire; a second tap on one sends nothing.
    private(set) var busy: Set<String> = []

    private var generation = 0
    /// What the rows on screen were read for.
    private var loadedKey: CampaignListKey?
    private var reads = CampaignListReads.none

    // Row metrics: requested for rows on screen, coalesced and fetched a few at a time.
    @ObservationIgnored private var visible: Set<String> = []
    @ObservationIgnored private var wantStats: Set<String> = []
    @ObservationIgnored private var wantProgress: Set<String> = []
    @ObservationIgnored private var metricsTask: Task<Void, Never>?
    @ObservationIgnored private var metricsGeneration = 0

    // MARK: Derived

    var isSearching: Bool {
        !trimmedQuery.isEmpty
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The server lists newest first; any other order sorts only the rows loaded so far.
    var sortedCampaigns: [Campaign] {
        switch sort {
        case .newest: campaigns
        case .oldest: campaigns.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
        case .name: campaigns.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    /// Whether the order on screen covers only the loaded rows, not every campaign in the scope.
    var sortCoversLoadedOnly: Bool { sort != .newest && hasMore }

    var allCount: Int? { overview?.total }
    var runningCount: Int { overview?.active ?? 0 }
    var pausedCount: Int? { overview?.paused }
    var draftCount: Int? { overview?.draft }
    var finishedCount: Int? { overview?.completed }

    func folderCount(_ id: String) -> Int? {
        guard let overview else { return nil }
        return overview.folders?.first { $0.folderID == id }?.total ?? 0
    }

    func key(_ session: SessionStore) -> CampaignListKey {
        CampaignListKey(shell: session.shellIdentity, owner: session.workspaceOwner, query: trimmedQuery,
                        status: scope.statusParam, folder: scope.folderParam)
    }

    private func listParams(_ key: CampaignListKey, limit: Int = 50, cursor: String? = nil) -> [String: String?] {
        var params: [String: String?] = ["limit": String(limit)]
        if !key.query.isEmpty { params["q"] = key.query }
        if let status = key.status { params["status"] = status }
        if let folder = key.folder { params["folder"] = folder }
        if let cursor { params["cursor"] = cursor }
        return params
    }

    /// Runs `body` bound to the member and workspace the list was read for, so a late answer never lands in another.
    nonisolated private static func bound<T: Sendable>(_ owner: WorkspaceOwner?, _ body: @Sendable () async throws -> T) async throws -> T {
        try await WorkspaceContext.$owner.withValue(owner) { try await body() }
    }

    // MARK: Loading

    /// Loads for what's on screen: the same key refetches the rows reached (up to 200) and keeps them on transient failure; a new key starts clean.
    func load(_ api: APIClient, session: SessionStore) async {
        let key = key(session)
        let reads = CampaignListReads(CampaignAccess(session: session))
        generation += 1
        let gen = generation
        let same = key == loadedKey
        if !same { reset(for: key) }
        self.reads = reads
        isLoading = true
        if !hasLoaded { errorMessage = nil }
        let params = listParams(key, limit: same ? min(max(50, campaigns.count), 200) : 50)
        do {
            let page: CampaignListPage = try await Self.bound(key.owner) {
                try await api.get("campaigns", query: params)
            }
            guard gen == generation else { return }
            let rows = page.data ?? []
            withAnimation(.snappy) {
                campaigns = rows
                totalCount = (page.pagination?.total).map(Int.init)
                nextCursor = page.pagination?.nextCursor
                hasMore = page.pagination?.hasMore ?? false
            }
            // Metrics for campaigns that left the list go with them.
            let ids = Set(rows.map(\.id))
            rowStats = rowStats.filter { ids.contains($0.key) }
            progress = progress.filter { ids.contains($0.key) }
            visible.formIntersection(ids)
            errorMessage = nil
            moreError = nil
            hasLoaded = true
            isLoading = false
            loadedKey = key
            await loadOverview(api, owner: key.owner)
            // A refresh re-reads the metrics of the rows on screen.
            if same { requestMetrics(visible, api: api) }
        } catch {
            guard gen == generation else { return }
            isLoading = false
            switch CampaignReadFailure.classify(error) {
            case .silent:
                return
            case .transient:
                errorMessage = error.localizedDescription
            case .revoked:
                // Refused or read for someone else: nothing from before stays up.
                reset(for: key)
                errorMessage = error.localizedDescription
                hasLoaded = true
            }
        }
    }

    private func reset(for key: CampaignListKey) {
        metricsGeneration += 1
        metricsTask?.cancel()
        metricsTask = nil
        wantStats = []
        wantProgress = []
        visible = []
        campaigns = []
        rowStats = [:]
        progress = [:]
        totalCount = nil
        nextCursor = nil
        hasMore = false
        moreError = nil
        hasLoaded = false
        loadedKey = nil
        if key.owner != loadedKey?.owner { overview = nil }
    }

    /// Drops everything when the member or workspace changes, before the next load.
    func forget() {
        generation += 1
        if let loadedKey { reset(for: loadedKey) }
        overview = nil
        busy = []
        actionError = nil
        isLoading = false
        isLoadingMore = false
    }

    func loadOverview(_ api: APIClient, owner: WorkspaceOwner?) async {
        let gen = generation
        do {
            let fresh: CampaignsOverview = try await Self.bound(owner) { try await api.get("campaigns-overview") }
            guard gen == generation else { return }
            withAnimation(.snappy) { overview = fresh }
        } catch {
            // Counts that cannot be read show as unknown rather than as an old workspace's.
            if CampaignReadFailure.classify(error) == .revoked, gen == generation { overview = nil }
        }
    }

    func loadMore(_ api: APIClient, session: SessionStore) async {
        let key = key(session)
        guard key == loadedKey, hasMore, !isLoadingMore, let cursor = nextCursor else { return }
        let gen = generation
        isLoadingMore = true
        moreError = nil
        defer { if gen == generation { isLoadingMore = false } }
        let params = listParams(key, cursor: cursor)
        do {
            let page: CampaignListPage = try await Self.bound(key.owner) {
                try await api.get("campaigns", query: params)
            }
            guard gen == generation, key == loadedKey, cursor == nextCursor else { return }
            let known = Set(campaigns.map(\.id))
            let fresh = (page.data ?? []).filter { !known.contains($0.id) }
            withAnimation(.snappy) {
                campaigns.append(contentsOf: fresh)
                nextCursor = page.pagination?.nextCursor
                // A cursor that comes back unchanged would loop; stop there.
                hasMore = (page.pagination?.hasMore ?? false) && page.pagination?.nextCursor != cursor
            }
        } catch {
            guard gen == generation else { return }
            switch CampaignReadFailure.classify(error) {
            case .silent: return
            case .transient: moreError = error.localizedDescription
            case .revoked:
                reset(for: key)
                errorMessage = error.localizedDescription
                hasLoaded = true
            }
        }
    }

    // MARK: Row metrics

    /// A row came on screen; its numbers load with the other rows shown, a few calls at a time.
    func rowAppeared(_ id: String, api: APIClient) {
        visible.insert(id)
        requestMetrics([id], api: api)
    }

    func rowDisappeared(_ id: String) {
        visible.remove(id)
    }

    private func requestMetrics(_ ids: Set<String>, api: APIClient) {
        guard let key = loadedKey else { return }
        if reads.stats { wantStats.formUnion(ids) }
        if reads.progress { wantProgress.formUnion(ids) }
        guard metricsTask == nil, !(wantStats.isEmpty && wantProgress.isEmpty) else { return }
        let gen = metricsGeneration
        metricsTask = Task { [weak self] in
            // Gather the rows that appear together into one batch.
            try? await Task.sleep(for: .milliseconds(150))
            await self?.drainMetrics(api, key: key, generation: gen)
        }
    }

    private func drainMetrics(_ api: APIClient, key: CampaignListKey, generation gen: Int) async {
        defer { if gen == metricsGeneration { metricsTask = nil } }
        while gen == metricsGeneration, !Task.isCancelled {
            // Only rows still on screen are worth a call.
            wantStats.formIntersection(visible)
            wantProgress.formIntersection(visible)
            if !wantStats.isEmpty {
                let chunk = Array(wantStats.sorted().prefix(10))
                wantStats.subtract(chunk)
                await fetchStats(api, ids: chunk, owner: key.owner, generation: gen)
            } else if !wantProgress.isEmpty {
                let chunk = Array(wantProgress.sorted().prefix(3))
                wantProgress.subtract(chunk)
                await fetchProgress(api, ids: chunk, owner: key.owner, generation: gen)
            } else {
                return
            }
        }
    }

    /// All-time sends through today, inclusive, in the server's UTC calendar day.
    private static var todayUTC: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
    }

    private func fetchStats(_ api: APIClient, ids: [String], owner: WorkspaceOwner?, generation gen: Int) async {
        let to = Self.todayUTC
        do {
            let result: CampaignComparisonResult = try await Self.bound(owner) {
                try await api.get("analytics/campaigns/compare",
                                  query: ["ids": ids.joined(separator: ","), "from": "2000-01-01", "to": to])
            }
            // Only numbers read for the rows still listed, under the access they were read with, are kept.
            guard gen == metricsGeneration, let loadedKey, loadedKey.owner == owner, reads.stats else { return }
            let listed = Set(campaigns.map(\.id))
            withAnimation(.snappy) {
                for item in result.campaigns ?? [] {
                    guard let cid = item.campaignID, ids.contains(cid), listed.contains(cid) else { continue }
                    rowStats[cid] = CampaignRowStats(item)
                }
            }
        } catch {
            guard gen == metricsGeneration else { return }
            // One deleted or out-of-scope campaign refuses the whole batch; ask for each on its own once.
            if ids.count > 1, case let .server(status, _)? = error as? APIError, status == 404 {
                for id in ids { await fetchStats(api, ids: [id], owner: owner, generation: gen) }
                return
            }
            // Unknown stays unknown: the row shows no numbers rather than zeros.
            if CampaignReadFailure.classify(error) == .revoked { for id in ids { rowStats[id] = nil } }
        }
    }

    /// A campaign's lead counts by state, from a one-row contacts search.
    nonisolated static func leadCounts(_ api: APIClient, campaignID: String) async -> CampaignLeadCounts? {
        try? await fetchLeadCounts(api, campaignID: campaignID)
    }

    nonisolated static func fetchLeadCounts(_ api: APIClient, campaignID: String) async throws -> CampaignLeadCounts? {
        var body = ContactSearchBody()
        body.campaignIDs = [campaignID]
        let page: CampaignLeadsPage = try await api.post("contacts/search", body: body, query: ["limit": "1"])
        return page.leadCounts
    }

    private func fetchProgress(_ api: APIClient, ids: [String], owner: WorkspaceOwner?, generation gen: Int) async {
        let results = await withTaskGroup(of: (String, CampaignLeadCounts?).self) { group in
            for id in ids {
                group.addTask {
                    let counts = try? await Self.bound(owner) { try await Self.fetchLeadCounts(api, campaignID: id) }
                    return (id, counts ?? nil)
                }
            }
            var out: [(String, CampaignLeadCounts?)] = []
            for await result in group { out.append(result) }
            return out
        }
        guard gen == metricsGeneration else { return }
        withAnimation(.snappy) {
            for (id, counts) in results { if let counts { progress[id] = counts } }
        }
    }

    // MARK: Mutations

    /// Quick pause straight from the list row, after the member confirmed it; a start always goes through the launch review.
    func pause(_ api: APIClient, campaign: Campaign, owner: WorkspaceOwner?) async {
        guard !busy.contains(campaign.id) else { return }
        busy.insert(campaign.id)
        defer { busy.remove(campaign.id) }
        let gen = generation
        do {
            let _: CampaignActionResponse = try await Self.bound(owner) { try await api.post("campaigns/\(campaign.id)/stop") }
        } catch is CancellationError {
            return
        } catch RequestScopeError.signedOut {
            return
        } catch {
            actionError = error.localizedDescription
        }
        guard gen == generation else { return }
        await reread(api, id: campaign.id, owner: owner, scope: nil)
    }

    /// A start confirmed in the launch review for one row; the guard checks the campaign again right before posting.
    func start(_ api: APIClient, scope: CampaignWriteScope, attempt: CampaignLaunchAttempt) async -> CampaignStartOutcome {
        let id = attempt.reviewed.campaign.id
        guard !busy.contains(id) else { return .cancelled }
        // Held before the first await, so a second press or a row pause can't run alongside it.
        busy.insert(id)
        defer { busy.remove(id) }
        let gen = generation
        let outcome = await CampaignLaunchGuard.run(api, scope: scope, attempt: attempt)
        guard gen == generation, outcome != .outdated, outcome != .cancelled else { return outcome }
        await reread(api, id: id, owner: scope.owner, scope: scope)
        return outcome
    }

    /// Reads one row again after a status change was tried; a failed read keeps what is shown.
    private func reread(_ api: APIClient, id: String, owner: WorkspaceOwner?, scope: CampaignWriteScope?) async {
        let gen = generation
        do {
            let fresh: Campaign
            if let scope {
                fresh = try await CampaignLaunchGuard.bound(scope) { try await api.get("campaigns/\(id)") }
            } else {
                fresh = try await Self.bound(owner) { try await api.get("campaigns/\(id)") }
            }
            if gen == generation, let index = campaigns.firstIndex(where: { $0.id == id }) {
                withAnimation(.snappy) { campaigns[index] = fresh }
            }
        } catch {
            if gen == generation, CampaignReadFailure.classify(error) == .revoked {
                withAnimation(.snappy) { campaigns.removeAll { $0.id == id } }
            }
        }
        await loadOverview(api, owner: owner)
    }

    /// Sends the caller's exact bytes under its key, bound to where it was asked; the row joins only that workspace's list.
    func create(_ api: APIClient, scope: CampaignWriteScope, bodyData: Data, idempotencyKey: String) async throws -> Campaign {
        let campaign: Campaign = try await CampaignLaunchGuard.bound(scope) {
            try await api.request(.post, "campaigns", bodyData: bodyData, idempotencyKey: idempotencyKey)
        }
        guard let key = loadedKey, key.owner == scope.owner else { return campaign }
        // A new draft belongs only in a scope that lists drafts in its folder, with no search narrowing it.
        let fits = (key.status == nil || key.status == "draft") && key.query.isEmpty
            && (key.folder == nil || (campaign.folders ?? []).contains(key.folder ?? ""))
        if fits, !campaigns.contains(where: { $0.id == campaign.id }) {
            withAnimation(.snappy) {
                campaigns.insert(campaign, at: 0)
                if let total = totalCount { totalCount = total + 1 }
            }
        }
        await loadOverview(api, owner: scope.owner)
        return campaign
    }

    /// DELETE is scoped to the workspace; a 404 means it is already gone or belongs elsewhere.
    func delete(_ api: APIClient, campaign: Campaign, owner: WorkspaceOwner?) async throws {
        guard !busy.contains(campaign.id) else { return }
        busy.insert(campaign.id)
        defer { busy.remove(campaign.id) }
        do {
            let _: EmptyBody = try await Self.bound(owner) { try await api.delete("campaigns/\(campaign.id)") }
        } catch let error as APIError {
            if case let .server(status, _) = error, status == 404 {
                removeRow(campaign.id)
                throw CampaignActionError.notFound("This campaign was already deleted or is no longer in this workspace.")
            }
            throw error
        }
        removeRow(campaign.id)
        await loadOverview(api, owner: owner)
    }

    private func removeRow(_ id: String) {
        guard campaigns.contains(where: { $0.id == id }) else { return }
        withAnimation(.snappy) {
            campaigns.removeAll { $0.id == id }
            if let total = totalCount, total > 0 { totalCount = total - 1 }
        }
        rowStats[id] = nil
        progress[id] = nil
        visible.remove(id)
    }
}

extension CampaignListReads {
    static let none = CampaignListReads(stats: false, progress: false)

    init(stats: Bool, progress: Bool) {
        self.stats = stats
        self.progress = progress
    }
}

import Foundation
import SwiftUI

// MARK: - Scope

/// Which slice of the fleet the list shows. Every scope is a client-side
/// filter over the loaded rows; Issues, Reconnect and Paused sending also need
/// analytics statuses. A tag filter runs server-side on top of any scope.
enum MailboxScope: Hashable, CaseIterable {
    case all, warming, paused, issues, reconnect, sendingPaused, switchedOff, off

    var title: String {
        switch self {
        case .all: "All mailboxes"
        case .warming: "Warming"
        case .paused: "Warmup paused"
        case .issues: "Issues"
        case .reconnect: "Needs reconnect"
        case .sendingPaused: "Sending paused"
        case .switchedOff: "Switched off"
        case .off: "Warmup off"
        }
    }

    var icon: String {
        switch self {
        case .all: "tray.full"
        case .warming: "flame.fill"
        case .paused: "pause.circle"
        case .issues: "exclamationmark.triangle"
        case .reconnect: "key.slash"
        case .sendingPaused: "hand.raised"
        case .switchedOff: "power"
        case .off: "moon.zzz"
        }
    }

    var tone: Tone {
        switch self {
        case .all: .sky
        case .warming: .orange
        case .paused: .amber
        case .issues, .reconnect: .rose
        case .sendingPaused: .amber
        case .switchedOff, .off: .slate
        }
    }

    /// Scopes that read the analytics snapshot.
    var needsAnalytics: Bool { self == .issues || self == .reconnect || self == .sendingPaused }
    /// Warmup scopes need each row's warmup owner known, which a Cloud-warmed mailbox takes from Cloud's report.
    var isWarmup: Bool { self == .warming || self == .paused || self == .off }
}

/// What the member may read on the list, resolved from the session when a load starts.
struct MailboxListAccess: Equatable {
    /// `GET /emails` and the reads behind a row take View campaigns.
    var list: Bool
    /// `/analytics/accounts` takes View analytics.
    var analytics: Bool
    /// The allowance and every write take Manage mailboxes.
    var manage: Bool
}

/// What the list knows about one mailbox's warmup: this server's own fields, Warmbly Cloud's report, or neither yet.
enum MailboxRowWarmup: Equatable {
    case local(MailboxWarmupState)
    /// Enrolled in this server's Warmbly Cloud link; the activity is resolved from Cloud's report.
    case cloud(CloudWarmupActivity)
    case checking
    case unknown(String)

    var isCloud: Bool { if case .cloud = self { true } else { false } }

    /// Known well enough to count in a warmup filter.
    var counts: Bool {
        switch self {
        case .local: true
        case .cloud(let activity): ![.unreported, .connecting, .removing, .needsCredential].contains(activity)
        case .checking, .unknown: false
        }
    }
}

/// One list re-read for a bulk report, with the Cloud read from that same reload (nil when none was made).
struct MailboxListRead {
    var accounts: [EmailAccount]
    var cloud: MailboxCloudLink.Read?

    /// Who warms a mailbox by this read; anything unread or unreadable is nil, never local.
    func owner(_ id: String) -> MailboxCloudOwnership? {
        guard let cloud else { return nil }
        let owner = MailboxCloudLink.ownership(cloud, id: id)
        return owner.isKnown ? owner : nil
    }
}

/// The member, workspace, search and tag a set of rows and its cursor were read for.
struct MailboxListKey: Equatable {
    var owner: WorkspaceOwner
    var query: String
    var tagID: String?
}

// MARK: - Store

/// List-screen store: the mailbox rows plus the per-account health snapshot
/// from `/analytics/accounts`, merged by id, and the partner enablement rows of
/// a managed workspace. Owns multi-select and the bulk routes behind the
/// floating selection bar.
///
/// Every read is bound to the member and workspace it started in and tagged
/// with a generation. A new generation cancels the page and drain tasks of the
/// last one and clears their flags, so an answer from an earlier search, tag,
/// page or workspace never replaces what is on screen now and never leaves a
/// spinner behind.
@MainActor
@Observable
final class MailboxesStore {
    /// How `load` treats the rows already on screen.
    enum LoadMode {
        /// Start again from the first page (search, tag, pull to refresh, permission change).
        case replace
        /// A realtime change: refresh the first page and keep the later pages already opened for the same list.
        case refresh
    }

    private(set) var accounts: [EmailAccount] = []
    private(set) var statuses: [String: AccountAnalytics] = [:]
    private(set) var partnerRows: [String: MailboxPartnerRow] = [:]
    private(set) var allowance: MailboxAllowance?
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    /// Reading every page for a status filter.
    private(set) var isDraining = false
    private(set) var loadError: String?
    /// A later page failed; the cursor is kept so it can be retried.
    private(set) var pageError: String?
    private(set) var nextCursor: String?
    /// The server's total for the current search and tag, from the first page.
    private(set) var totalCount: Int?
    /// The list needs View campaigns, which this member does not hold here.
    private(set) var accessDenied = false
    /// The member and workspace the rows were read for; a switch clears them before the next read.
    private(set) var owner: WorkspaceOwner?
    /// The search and tag the loaded rows and cursor belong to; later pages always continue this list.
    private(set) var listKey: MailboxListKey?
    /// Loaded mailboxes whose health read failed, so a status filter can say it is incomplete.
    private(set) var statusGapIDs: Set<String> = []
    /// Why the last health read failed, while any gap remains.
    private(set) var statusError: String?
    /// Status filters read pages on their own up to this many rows; "Continue checking" raises it.
    private(set) var drainCeiling = MailboxesStore.wholeFleetCap
    var actionError: String?
    var actionNotice: String?
    var query = ""
    /// A tag id; filters server-side.
    var tagID: String?
    /// A status filter is open, so loads keep reading pages until the fleet (or the ceiling) is covered.
    var wantsWholeFleet = false

    /// Status filters read at most this many rows on their own; past it the member chooses to go on.
    static let wholeFleetCap = 5000
    private static let pageSize = 200
    /// `/analytics/accounts` accepts at most this many `email_ids` (config.AccountStatusMaxIDs).
    private static let statusChunk = 200

    /// The list's one Warmbly Cloud read, shared by every row and made once per reload; nil while unread.
    private(set) var cloudRead: MailboxCloudLink.Read?
    /// A newer reload is reading it again; the rows keep the last read until it answers.
    private(set) var isCheckingCloud = false

    @ObservationIgnored private var generation = 0
    /// The list generation `cloudRead` belongs to; an older read is shown but never settles a run.
    @ObservationIgnored private var cloudGeneration = -1
    /// `auth/config`'s self-hosting answer, read once per member and workspace; nil until it answers.
    @ObservationIgnored private var selfHosted: Bool?
    @ObservationIgnored private var access: MailboxListAccess?
    @ObservationIgnored private var pageTask: Task<Void, Never>?
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    @ObservationIgnored private var drainToken = 0
    /// Cursors already followed in this generation; a repeat means the server is looping.
    @ObservationIgnored private var seenCursors: Set<String> = []
    @ObservationIgnored private var repeatedCursor: String?
    /// Bumped with every new list, so a footer waiting on the same cursor asks again after a reload.
    private(set) var listEpoch = 0

    // MARK: Derived stats

    var allCount: Int { totalCount ?? accounts.count }
    /// More rows exist on the server than are loaded.
    var isPartial: Bool { nextCursor != nil }
    /// A status filter stopped at its ceiling rather than at the end of the fleet; the member can continue.
    var hitWholeFleetCap: Bool { isPartial && accounts.count >= drainCeiling }
    /// Loaded mailboxes with no health data, which the status filters cannot place.
    var statusGapCount: Int { statusGapIDs.count }

    /// A scope's count is a floor while rows are unread, health is missing (health scopes) or warmup is unconfirmed (warmup scopes).
    func countIsFloor(_ scope: MailboxScope) -> Bool {
        guard scope != .all else { return false }
        return isPartial || (scope.needsAnalytics && statusGapCount > 0) || (scope.isWarmup && warmupUnconfirmedCount > 0)
    }

    /// Who warms a loaded mailbox and what it is doing, from this server's row or the list's Cloud read.
    func warmup(_ account: EmailAccount) -> MailboxRowWarmup {
        guard let cloudRead else { return .checking }
        switch MailboxCloudLink.ownership(cloudRead, id: account.id) {
        case .notApplicable, .local: return .local(account.warmupState)
        case .cloud(let row): return .cloud(CloudWarmupActivity(row))
        case .hidden: return .unknown("Your role can't read this server's Warmbly Cloud link, so who warms it isn't confirmed here.")
        case .checking: return .checking
        case .unknown(let why): return .unknown(why)
        }
    }

    /// Loaded mailboxes no warmup filter can place yet: checking, unreadable, or Cloud's report missing or settling.
    var warmupUnconfirmedCount: Int { accounts.filter { !warmup($0).counts }.count }

    /// Why the list's Cloud read gave no answer, when it didn't.
    var cloudIssue: String? {
        switch cloudRead {
        case .failed(let message)?: message
        case .hidden?: "Your role can't read this server's Warmbly Cloud link."
        default: nil
        }
    }

    /// The health row from the last read that answered for this mailbox; nil while its newest read failed.
    func currentStatus(_ id: String) -> AccountAnalytics? {
        statusGapIDs.contains(id) ? nil : statuses[id]
    }

    /// Switched off here, so nothing this server warms flows until it is switched on.
    private static func runsHere(_ account: EmailAccount) -> Bool { account.status == nil || account.status == "active" }

    func matches(_ account: EmailAccount, _ scope: MailboxScope) -> Bool {
        switch scope {
        case .warming, .paused, .off:
            switch warmup(account) {
            case .local(let state):
                switch scope {
                case .warming: return state == .active && Self.runsHere(account)
                case .paused: return account.isWarmupPaused && Self.runsHere(account)
                default: return account.isWarmupOff
                }
            case .cloud(let activity):
                switch scope {
                case .warming: return activity == .active
                case .paused: return activity == .paused || activity == .receiveOnly
                default: return activity == .off || activity == .inactive
                }
            case .checking, .unknown:
                return false
            }
        default:
            break
        }
        return switch scope {
        case .all, .warming, .paused, .off: true
        case .issues: currentStatus(account.id)?.health?.hasIssue == true
        case .reconnect: currentStatus(account.id)?.credentialError != nil || account.status == "revoked"
        case .sendingPaused:
            currentStatus(account.id)?.sendPause != nil || currentStatus(account.id)?.sendLifecycle?.state == "reserve"
                || !(currentStatus(account.id)?.sendRecoveryReason ?? "").isEmpty
        case .switchedOff: account.status == "inactive"
        }
    }

    var warmingCount: Int { count(for: .warming) }
    var issueCount: Int { count(for: .issues) }

    /// All is the server's total; every other scope counts the loaded rows (see `countIsFloor`).
    func count(for scope: MailboxScope) -> Int {
        scope == .all ? allCount : accounts.filter { matches($0, scope) }.count
    }

    func isLocked(_ account: EmailAccount) -> Bool {
        account.isLivePurchase || partnerRows[account.id]?.managed == true
    }

    // MARK: Selection

    private(set) var selectedIDs: Set<String> = []
    var isSelecting = false

    var selectedCount: Int { selectedIDs.count }

    /// Selected mailboxes that are cancelled or removed elsewhere (bought, or attached by a partner).
    var lockedSelectedCount: Int {
        accounts.filter { selectedIDs.contains($0.id) && isLocked($0) }.count
    }

    func isSelected(_ id: String) -> Bool { selectedIDs.contains(id) }

    func toggleSelected(_ id: String) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }

    /// Selecting holds the rows still: a status drain pauses until the selection ends.
    func enterSelection(with id: String? = nil) {
        pauseDrain()
        withAnimation(.snappy) {
            isSelecting = true
            if let id { selectedIDs.insert(id) }
        }
    }

    func exitSelection() {
        withAnimation(.snappy) {
            isSelecting = false
            selectedIDs.removeAll()
        }
    }

    /// Toggle select-all over the rows currently visible in the list.
    func selectAll(_ ids: [String]) {
        withAnimation(.snappy) {
            if allSelected(of: ids) { selectedIDs.removeAll() } else { selectedIDs = Set(ids) }
        }
    }

    func allSelected(of ids: [String]) -> Bool {
        !ids.isEmpty && ids.allSatisfy { selectedIDs.contains($0) }
    }

    /// Keeps only selected rows that are still shown, after a filter or reload changed them.
    func keepSelection(within ids: [String]) {
        selectedIDs.formIntersection(ids)
    }

    // MARK: Loading

    /// Drops everything read for another member or workspace, so no stale row is acted on after a switch.
    func reset(for owner: WorkspaceOwner?) {
        guard owner != self.owner else { return }
        beginGeneration()
        accounts = []
        statuses = [:]
        partnerRows = [:]
        allowance = nil
        cloudRead = nil
        cloudGeneration = -1
        isCheckingCloud = false
        selfHosted = nil
        totalCount = nil
        nextCursor = nil
        listKey = nil
        statusGapIDs = []
        statusError = nil
        hasLoaded = false
        isLoading = false
        loadError = nil
        accessDenied = false
        access = nil
        // The first bind keeps what the screen set; a different member or workspace starts clean.
        if self.owner != nil {
            tagID = nil
            query = ""
            wantsWholeFleet = false
        }
        selectedIDs.removeAll()
        isSelecting = false
        self.owner = owner
    }

    /// Starts a new generation: the last one's page and drain tasks stop and their flags clear here, since stale tasks never touch state.
    private func beginGeneration() {
        generation += 1
        isCheckingCloud = false
        listEpoch += 1
        repeatedCursor = nil
        pageTask?.cancel()
        pageTask = nil
        drainTask?.cancel()
        drainTask = nil
        drainToken += 1
        isLoadingMore = false
        isDraining = false
        seenCursors = []
    }

    /// Reads the first page, side data and, under a status filter, more pages; a newer load or a switch discards the answer.
    func load(_ api: APIClient, access: MailboxListAccess, owner: WorkspaceOwner?, mode: LoadMode = .replace) async {
        reset(for: owner)
        guard let owner else { return }
        let key = MailboxListKey(owner: owner, query: query.trimmingCharacters(in: .whitespacesAndNewlines), tagID: tagID)
        // Later pages are kept only for the very list they belong to, read with the same permissions.
        let keepPages = mode == .refresh && hasLoaded && key == listKey && access == self.access
            && loadError == nil && !accessDenied
        let keptRows = keepPages ? accounts : []
        let keptCursor = nextCursor
        let keptPageError = pageError
        beginGeneration()
        let gen = generation
        self.access = access

        guard access.list else {
            withAnimation {
                accounts = []
                statuses = [:]
                totalCount = nil
                nextCursor = nil
            }
            listKey = key
            statusGapIDs = []
            statusError = nil
            pageError = nil
            accessDenied = true
            loadError = nil
            hasLoaded = true
            isLoading = false
            selectedIDs.removeAll()
            isSelecting = false
            if access.manage { await loadAllowance(api, gen: gen, owner: owner) }
            return
        }

        if !keepPages {
            pageError = nil
            drainCeiling = Self.wholeFleetCap
        }
        isLoading = true
        // Whether the server is hosted is asked beside the first page, so a hosted list never shows Cloud as checking.
        let knownHosting = selfHosted
        async let hosting = Self.hosting(api, known: knownHosting)
        do {
            let page: ListResponse<EmailAccount> = try await Self.bound(owner) {
                try await api.get("emails", query: Self.params(key, cursor: nil))
            }
            guard gen == generation else { return }
            let resolved = await hosting
            guard gen == generation else { return }
            if selfHosted == nil { selfHosted = resolved }
            if selfHosted == false {
                cloudRead = .notApplicable
                cloudGeneration = gen
            }
            let fresh = Self.unique(page.data)
            let freshCursor = page.pagination?.nextCursor
            let tail = keepPages && freshCursor != nil ? Self.tail(after: fresh, in: keptRows) : []
            withAnimation {
                accounts = fresh + tail
                totalCount = page.pagination?.total.map { Int($0) } ?? (freshCursor == nil ? fresh.count : nil)
            }
            if tail.isEmpty {
                nextCursor = freshCursor
                pageError = nil
            } else {
                // The opened pages stay, and so does the place to continue from.
                nextCursor = keptCursor
                pageError = keptCursor == nil ? nil : keptPageError
                drainCeiling = max(drainCeiling, accounts.count)
            }
            if let freshCursor { seenCursors.insert(freshCursor) }
            if let nextCursor { seenCursors.insert(nextCursor) }
            listKey = key
            accessDenied = false
            loadError = nil
            let ids = Set(accounts.map(\.id))
            if access.analytics {
                statuses = statuses.filter { ids.contains($0.key) }
                statusGapIDs.formIntersection(ids)
            } else {
                statuses = [:]
                statusGapIDs = []
                statusError = nil
            }
        } catch {
            guard gen == generation else { return }
            isLoading = false
            if Self.isCancellation(error) { return }
            if (error as? APIError)?.httpStatusForMailbox == 403 {
                denyList()
            } else {
                loadError = error.localizedDescription
            }
            hasLoaded = true
            return
        }
        isLoading = false
        hasLoaded = true
        selectedIDs.formIntersection(accounts.map(\.id))
        if !access.manage { isSelecting = false; selectedIDs.removeAll() }

        // Health is re-read for the first page; kept rows keep theirs unless a read failed for them.
        let firstIDs = Array(accounts.prefix(Self.pageSize).map(\.id))
        let statusIDs = access.analytics ? firstIDs + statusGapIDs.filter { !firstIDs.contains($0) } : []
        async let s: Void = loadStatuses(api, ids: statusIDs, gen: gen, owner: owner)
        async let p: Void = loadPartnerRows(api, gen: gen, owner: owner)
        async let a: Void = loadAllowance(api, gen: gen, owner: owner, when: access.manage)
        async let c: Void = loadCloud(api, gen: gen, owner: owner, manage: access.manage)
        _ = await (s, p, a, c)
        guard gen == generation else { return }
        startDrain(api)
    }

    /// Next page of the same list, shared by concurrent callers; a failure keeps the cursor, a repeated cursor stops with an error.
    func loadMore(_ api: APIClient, access: MailboxListAccess) async {
        if let pageTask {
            await pageTask.value
            return
        }
        guard let owner, let key = listKey, key.owner == owner, let cursor = nextCursor,
              hasLoaded, !isLoading, access.list, access == self.access else { return }
        let gen = generation
        isLoadingMore = true
        pageError = nil
        let task = Task { [weak self] () -> Void in
            guard let self else { return }
            await self.readPage(api, key: key, cursor: cursor, gen: gen)
        }
        pageTask = task
        await task.value
    }

    private func readPage(_ api: APIClient, key: MailboxListKey, cursor: String, gen: Int) async {
        let page: ListResponse<EmailAccount>
        do {
            page = try await Self.bound(key.owner) { try await api.get("emails", query: Self.params(key, cursor: cursor)) }
        } catch {
            guard gen == generation else { return }
            isLoadingMore = false
            pageTask = nil
            if Self.isCancellation(error) { return }
            if (error as? APIError)?.httpStatusForMailbox == 403 {
                denyList()
            } else {
                pageError = error.localizedDescription
            }
            return
        }
        guard gen == generation else { return }
        guard nextCursor == cursor else {
            isLoadingMore = false
            pageTask = nil
            return
        }
        let known = Set(accounts.map(\.id))
        let fresh = Self.unique(page.data).filter { !known.contains($0.id) }
        let next = page.pagination?.nextCursor
        withAnimation { accounts += fresh }
        if let next, next == cursor || seenCursors.contains(next) {
            // The server handed back a page already read; stop rather than loop.
            nextCursor = next
            repeatedCursor = next
            pageError = "The server returned a page that was already loaded."
        } else {
            nextCursor = next
            if let next { seenCursors.insert(next) }
        }
        isLoadingMore = false
        pageTask = nil
        if access?.analytics == true, !fresh.isEmpty, let owner = self.owner {
            await loadStatuses(api, ids: fresh.map(\.id), gen: gen, owner: owner)
        }
    }

    /// Lost View campaigns mid-list: nothing read under it stays on screen.
    private func denyList() {
        drainTask?.cancel()
        drainTask = nil
        drainToken += 1
        isDraining = false
        accessDenied = true
        withAnimation {
            accounts = []
            statuses = [:]
        }
        statusGapIDs = []
        statusError = nil
        nextCursor = nil
        totalCount = nil
        loadError = nil
        pageError = nil
        selectedIDs.removeAll()
        isSelecting = false
    }

    // MARK: Status filter drain

    /// Background paging under a status filter up to `drainCeiling`; idempotent, never during multi-select or after a page error.
    func startDrain(_ api: APIClient) {
        guard wantsWholeFleet, !isSelecting, drainTask == nil, hasLoaded, !isLoading, !accessDenied,
              nextCursor != nil, pageError == nil, !hitWholeFleetCap, let access, access.list else { return }
        let gen = generation
        drainToken += 1
        let token = drainToken
        isDraining = true
        drainTask = Task { [weak self] in
            while let self, gen == self.generation, token == self.drainToken, !Task.isCancelled,
                  self.wantsWholeFleet, !self.isSelecting, self.nextCursor != nil, self.pageError == nil,
                  !self.hitWholeFleetCap {
                let before = self.nextCursor
                await self.loadMore(api, access: access)
                // Nothing moved (a stale or refused page): stop instead of spinning.
                if self.nextCursor == before, self.pageError == nil { break }
            }
            guard let self, token == self.drainToken else { return }
            self.isDraining = false
            self.drainTask = nil
        }
    }

    /// The filter closed or a search is being typed: stop reading pages. An in-flight page still lands.
    func stopDrain() {
        wantsWholeFleet = false
        pauseDrain()
    }

    private func pauseDrain() {
        drainTask?.cancel()
        drainTask = nil
        drainToken += 1
        isDraining = false
    }

    /// The member chose to read past the automatic ceiling: another `wholeFleetCap` rows.
    func continueChecking(_ api: APIClient) {
        drainCeiling = accounts.count + Self.wholeFleetCap
        wantsWholeFleet = true
        startDrain(api)
    }

    /// Retries the failed page, then resumes a status drain if one is wanted.
    func retryPage(_ api: APIClient, access: MailboxListAccess) async {
        guard pageError != nil else { return }
        // A cursor the server already repeated is not followed again; the list is read from the top.
        if let cursor = nextCursor, cursor == repeatedCursor {
            repeatedCursor = nil
            await load(api, access: access, owner: owner, mode: .replace)
            return
        }
        pageError = nil
        await loadMore(api, access: access)
        startDrain(api)
    }

    // MARK: Side reads

    /// Health for exactly these rows in server-sized chunks; a failed chunk is a gap, never read as "no match".
    private func loadStatuses(_ api: APIClient, ids: [String], gen: Int, owner: WorkspaceOwner) async {
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start..<min(start + Self.statusChunk, ids.count)])
            start += Self.statusChunk
            let query: [String: String?] = ["email_ids": chunk.joined(separator: ","), "limit": "\(chunk.count)"]
            do {
                let page: ListResponse<AccountAnalytics> = try await Self.bound(owner) {
                    try await api.get("analytics/accounts", query: query)
                }
                guard gen == generation else { return }
                // Only one row per requested id is taken; a stray or repeated id is held as missing.
                let asked = Dictionary(chunk.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
                var answered: [String: AccountAnalytics] = [:]
                var repeated = Set<String>()
                for row in page.data {
                    guard let id = asked[row.id.lowercased()] else { continue }
                    if answered[id] != nil { repeated.insert(id) } else { answered[id] = row }
                }
                for id in repeated { answered.removeValue(forKey: id) }
                withAnimation {
                    // A clean answer replaces the chunk, so an id it left out keeps no older reading.
                    for id in chunk { statuses[id] = answered[id] }
                }
                // A mailbox the snapshot has no row for has no health yet; that is not a failure.
                statusGapIDs.subtract(chunk)
                statusGapIDs.formUnion(repeated)
                if !repeated.isEmpty {
                    statusError = "The health answer repeated \(repeated.count == 1 ? "a mailbox" : "\(repeated.count) mailboxes"), so \(repeated.count == 1 ? "it was" : "they were") left out."
                }
                if statusGapIDs.isEmpty { statusError = nil }
            } catch {
                guard gen == generation else { return }
                if Self.isCancellation(error) { return }
                statusGapIDs.formUnion(chunk)
                statusError = (error as? APIError)?.httpStatusForMailbox == 403
                    ? "Your role here can't read mailbox health."
                    : error.localizedDescription
                // Refused for the role: every mailbox not yet read stays missing too.
                if (error as? APIError)?.httpStatusForMailbox == 403 {
                    statusGapIDs.formUnion(ids[min(start, ids.count)...])
                    return
                }
            }
        }
    }

    /// Re-reads health for the loaded mailboxes whose last read failed.
    func retryStatuses(_ api: APIClient) async {
        guard let owner, access?.analytics == true, !statusGapIDs.isEmpty else { return }
        let ids = accounts.map(\.id).filter { statusGapIDs.contains($0) }
        await loadStatuses(api, ids: ids, gen: generation, owner: owner)
    }

    /// Only a managed workspace has rows; anywhere else the list is empty.
    private func loadPartnerRows(_ api: APIClient, gen: Int, owner: WorkspaceOwner) async {
        guard let page: ListResponse<MailboxPartnerRow> = try? await Self.bound(owner, { try await api.get("emails/partner") }) else { return }
        guard gen == generation else { return }
        partnerRows = Dictionary(page.data.map { ($0.emailAccountID, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    /// One Cloud link read per reload, skipped on hosted servers or without access; stale or foreign answers are dropped.
    private func loadCloud(_ api: APIClient, gen: Int, owner: WorkspaceOwner, manage: Bool) async {
        if selfHosted == nil {
            let answer = await StoreServer.selfHosted(api)
            guard gen == generation, owner == self.owner else { return }
            selfHosted = answer
        }
        let read: MailboxCloudLink.Read
        if selfHosted == false {
            read = .notApplicable
        } else if !manage {
            read = .hidden
        } else {
            isCheckingCloud = true
            read = (try? await Self.bound(owner) { await MailboxCloudLink.read(api) }) ?? .failed("The workspace changed.")
            guard gen == generation, owner == self.owner else { return }
        }
        guard gen == generation, owner == self.owner else { return }
        isCheckingCloud = false
        withAnimation { cloudRead = read }
        cloudGeneration = gen
    }

    /// The rows and the Cloud read of the reload that just finished, for a bulk report checking unconfirmed rows.
    var currentRead: MailboxListRead {
        MailboxListRead(accounts: accounts, cloud: cloudGeneration == generation ? cloudRead : nil)
    }

    private func loadAllowance(_ api: APIClient, gen: Int, owner: WorkspaceOwner, when allowed: Bool = true) async {
        guard allowed else { return }
        guard let value: MailboxAllowance = try? await Self.bound(owner, { try await api.get("emails/allowance") }) else { return }
        guard gen == generation else { return }
        allowance = value
    }

    /// Re-reads the allowance alone, e.g. when its sheet opens.
    func refreshAllowance(_ api: APIClient) async throws {
        guard let owner else { return }
        let gen = generation
        let value: MailboxAllowance = try await Self.bound(owner) { try await api.get("emails/allowance") }
        guard gen == generation else { return }
        allowance = value
    }

    // MARK: Helpers

    private static func params(_ key: MailboxListKey, cursor: String?) -> [String: String?] {
        var params: [String: String?] = ["limit": "\(pageSize)"]
        if !key.query.isEmpty { params["q"] = key.query }
        if let tag = key.tagID { params["tag"] = tag }
        if let cursor { params["cursor"] = cursor }
        return params
    }

    /// First occurrence wins, so a duplicated id never renders twice.
    private static func unique(_ rows: [EmailAccount]) -> [EmailAccount] {
        var seen = Set<String>()
        return rows.filter { seen.insert($0.id).inserted }
    }

    /// Opened rows that sort after a fresh first page, kept on refresh; ones inside its range but missing are dropped, none if unknown.
    private static func tail(after fresh: [EmailAccount], in old: [EmailAccount]) -> [EmailAccount] {
        guard let last = fresh.last, !old.isEmpty else { return [] }
        let freshIDs = Set(fresh.map(\.id))
        if let index = old.firstIndex(where: { $0.id == last.id }) {
            return old[(index + 1)...].filter { !freshIDs.contains($0.id) }
        }
        guard let boundary = last.createdAt else { return [] }
        return old.filter { row in
            guard !freshIDs.contains(row.id), let created = row.createdAt else { return false }
            return created < boundary || (created == boundary && row.id < last.id)
        }
    }

    private static func bound<T>(_ owner: WorkspaceOwner, _ operation: () async throws -> T) async throws -> T {
        try await WorkspaceContext.$owner.withValue(owner) { try await operation() }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        if let scope = error as? RequestScopeError, scope != .serverChanged { return true }
        return (error as? URLError)?.code == .cancelled
    }

    /// Optimistic insert from the connect flow; realtime refreshes the rest.
    func insert(_ account: EmailAccount) {
        withAnimation {
            if let index = accounts.firstIndex(where: { $0.id == account.id }) {
                accounts[index] = account
            } else {
                accounts.insert(account, at: 0)
                if let total = totalCount { totalCount = total + 1 }
            }
        }
    }

    func replace(_ account: EmailAccount) {
        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            withAnimation { accounts[index] = account }
        }
    }

    // MARK: Row actions (throw so a WorkspaceAction can retry after reauth)

    /// start | pause | resume after a re-read confirms what was reviewed; Cloud-warmed mailboxes change from their detail, `tapped` stops a rerun as someone else.
    func warmupAction(_ api: APIClient, id: String, action: String, reviewed: MailboxWarmupState, tapped: WorkspaceOwner? = nil) async throws {
        guard access?.manage == true, let asked = owner, tapped == nil || tapped == asked else {
            throw WorkspaceIssue("Changing warmup needs the Manage mailboxes permission in this workspace, so nothing was sent.")
        }
        guard let identity = MailboxIdentity(id: id, owner: asked) else {
            throw WorkspaceIssue(MailboxRecordCopy.mismatchedRead)
        }
        let known = selfHosted
        let read: MailboxCloudLink.Read = known == false
            ? .notApplicable
            : ((try? await Self.bound(asked) { await MailboxCloudLink.read(api) }) ?? .failed("The workspace changed."))
        guard asked == owner, access?.manage == true else { throw WorkspaceIssue(MailboxRecordCopy.staleScope) }
        switch MailboxCloudLink.ownership(read, id: id) {
        case .notApplicable, .local: break
        case .cloud:
            throw WorkspaceIssue("Warmbly Cloud warms this mailbox, so nothing was changed here. Open the mailbox to change its Cloud warmup.")
        case .hidden, .checking, .unknown:
            throw WorkspaceIssue("Warmbly couldn't confirm whether Warmbly Cloud warms this mailbox, so nothing was changed. Try again from the mailbox.")
        }
        let fresh: EmailAccount = try await Self.bound(asked) { try await api.get("emails/\(id)") }
        guard asked == owner, access?.manage == true else { throw WorkspaceIssue(MailboxRecordCopy.staleScope) }
        guard identity.confirms(fresh) else { throw WorkspaceIssue(MailboxRecordCopy.mismatchedRead) }
        replace(fresh)
        guard fresh.warmupState == reviewed else {
            throw WorkspaceIssue("This mailbox's warmup changed since you confirmed, so nothing was sent. It's now \(fresh.warmupState.title.lowercased()).")
        }
        guard action == "pause" || Self.runsHere(fresh) else {
            throw WorkspaceIssue("This mailbox was switched off since you confirmed, so nothing was sent. Switch it on first.")
        }
        let updated: EmailAccount = try await Self.bound(asked) { try await api.post("emails/\(id)/warmup/\(action)") }
        guard asked == owner, identity.confirms(updated) else { throw WorkspaceIssue(MailboxRecordCopy.unconfirmedWrite) }
        replace(updated)
    }

    private nonisolated static func hosting(_ api: APIClient, known: Bool?) async -> Bool? {
        if let known { return known }
        return await StoreServer.selfHosted(api)
    }

    /// Switches the tapped mailbox for whoever tapped it; an answer for another mailbox or workspace is never shown.
    func setStatus(_ api: APIClient, id: String, on: Bool, tapped: WorkspaceOwner? = nil) async throws {
        guard access?.manage == true, let asked = owner, tapped == nil || tapped == asked else {
            throw WorkspaceIssue("Switching a mailbox needs the Manage mailboxes permission in this workspace, so nothing was sent.")
        }
        guard let identity = MailboxIdentity(id: id, owner: asked) else { throw WorkspaceIssue(MailboxRecordCopy.mismatchedRead) }
        let updated: EmailAccount = try await Self.bound(asked) {
            try await api.patch("emails/\(id)", body: MailboxUpdateBody(status: on ? "active" : "inactive"))
        }
        guard asked == owner, identity.confirms(updated) else { throw WorkspaceIssue(MailboxRecordCopy.unconfirmedWrite) }
        replace(updated)
    }

    func deleteAccount(_ api: APIClient, id: String) async throws {
        let _: EmptyBody = try await api.delete("emails/\(id)")
        withAnimation {
            accounts.removeAll { $0.id == id }
            statuses.removeValue(forKey: id)
            selectedIDs.remove(id)
            if let total = totalCount { totalCount = max(0, total - 1) }
        }
    }

    // MARK: Bulk actions

    /// The server takes at most this many ids per call.
    private static let bulkMax = 500

    /// One call per chunk, each under its own Idempotency-Key; used by removal, which checks each chunk first.
    private func bulk(_ api: APIClient, _ path: String, ids: [String], extra: WorkspaceDocument = [:]) async throws -> MailboxBulkResponse {
        var out = MailboxBulkResponse(succeeded: 0, failed: 0, results: [])
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start..<min(start + Self.bulkMax, ids.count)])
            var body = extra
            body["email_ids"] = .strings(chunk)
            let res: MailboxBulkResponse = try await api.request(
                .post, "emails/bulk/\(path)",
                bodyData: try APIClient.encoder.encode(body),
                idempotencyKey: UUID().uuidString
            )
            out.succeeded = (out.succeeded ?? 0) + (res.succeeded ?? 0)
            out.failed = (out.failed ?? 0) + (res.failed ?? 0)
            out.results = (out.results ?? []) + (res.results ?? [])
            start += Self.bulkMax
        }
        return out
    }

    // Edit, warmup lifecycle and status runs live in `MailboxBulkActionRun`, which reports each mailbox.

    /// What removing these mailboxes does on the Cloud side, read before the confirmation is shown.
    func removalPlan(_ api: APIClient, ids: [String]) async -> MailboxRemovalPlan {
        let locked = ids.filter { id in accounts.first { $0.id == id }.map(isLocked) ?? false }
        let removable = ids.filter { !locked.contains($0) }
        let read: MailboxCloudLink.Read = selfHosted == false ? .notApplicable : await MailboxCloudLink.read(api)
        var kinds: [String: MailboxCloudDisconnect] = [:]
        var unknown: [String] = []
        for id in removable {
            if let kind = MailboxCloudLink.ownership(read, id: id).disconnectKind { kinds[id] = kind } else { unknown.append(id) }
        }
        var reason: String?
        if case .failed(let message) = read { reason = message }
        if case .hidden = read { reason = "Your role can't read this server's Warmbly Cloud link." }
        return MailboxRemovalPlan(removable: removable, locked: locked, kinds: kinds, unknown: unknown, reason: reason)
    }

    /// Removes exactly the reviewed mailboxes, rechecking Cloud handling before each chunk; a change stops and keeps what succeeded.
    func bulkRemove(_ api: APIClient, reviewed plan: MailboxRemovalPlan) async throws {
        let ids = plan.removable.filter { plan.kinds[$0] != nil }
        guard !ids.isEmpty else {
            actionNotice = "Nothing was removed: bought and partner-attached mailboxes are cancelled or removed elsewhere."
            return
        }
        var removed = 0
        var failures: [String] = []
        var failed = 0
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start..<min(start + Self.bulkMax, ids.count)])
            let now = await removalPlan(api, ids: chunk)
            let changed = chunk.filter { id in now.kinds[id] != plan.kinds[id] && accounts.contains { $0.id == id } }
            if !changed.isEmpty || !now.locked.isEmpty {
                throw WorkspaceIssue(removalStop(removed: removed, total: ids.count, failed: failed,
                    why: now.reason.map { "Warmbly couldn't confirm the Warmbly Cloud handling of the rest (\($0)), so they were left." }
                        ?? "The Warmbly Cloud handling or lock of some changed since you confirmed, so the rest were left. Review them again."))
            }
            let res: MailboxBulkResponse
            do {
                res = try await bulk(api, "delete", ids: chunk)
            } catch {
                guard removed > 0 || failed > 0, !(error is CancellationError), !(error is RequestScopeError) else { throw error }
                throw WorkspaceIssue(removalStop(removed: removed, total: ids.count, failed: failed, why: error.localizedDescription))
            }
            let gone = Set(res.results?.filter(\.ok).map(\.id) ?? [])
            removed += gone.count
            failed += res.failed ?? 0
            failures += res.results?.filter { !$0.ok }.compactMap(\.message) ?? []
            withAnimation {
                accounts.removeAll { gone.contains($0.id) }
                for id in gone { statuses.removeValue(forKey: id) }
                selectedIDs.subtract(gone)
                if let total = totalCount { totalCount = max(0, total - gone.count) }
            }
            start += Self.bulkMax
        }
        if failed > 0 {
            actionError = "Removed \(removed) of \(ids.count). \(failed) couldn't be removed\(failures.first.map { ": \($0)" } ?? ".")"
        }
        let skipped = plan.locked.count + plan.unknown.count
        if skipped > 0, actionError == nil {
            actionNotice = "Removed \(removed). \(skipped) \(skipped == 1 ? "mailbox was" : "mailboxes were") left in place."
        }
    }

    private func removalStop(removed: Int, total: Int, failed: Int, why: String) -> String {
        let done = removed > 0 ? "Removed \(removed) of \(total)" + (failed > 0 ? ", \(failed) failed" : "") + ". " : "Nothing was removed. "
        return done + why
    }

    /// Removes one mailbox after its reviewed Cloud handling is confirmed again.
    func deleteAccount(_ api: APIClient, id: String, reviewed: MailboxCloudDisconnect) async throws {
        let now = await removalPlan(api, ids: [id])
        guard let kind = now.kinds[id] else {
            throw WorkspaceIssue(now.locked.isEmpty
                ? "Warmbly couldn't confirm whether Warmbly Cloud handles this mailbox, so nothing was removed. Try again."
                : "This mailbox is now bought or partner-attached, so it's removed elsewhere.")
        }
        guard kind == reviewed else {
            throw WorkspaceIssue("Whether Warmbly Cloud handles this mailbox changed since you confirmed, so nothing was removed. Review it again.")
        }
        try await deleteAccount(api, id: id)
    }

    /// `PATCH /emails/tags` takes at most this many mailboxes and this many tags per side (`models.BulkEmailTags`).
    static let tagMailboxMax = 1000
    static let tagMax = 100

    /// PATCH /emails/tags add or remove in server-sized chunks; set semantics make a repeated chunk harmless.
    func bulkTags(_ api: APIClient, ids: [String], add: [String], remove: [String]) async throws {
        guard add.count <= Self.tagMax, remove.count <= Self.tagMax else {
            throw WorkspaceIssue("Choose at most \(Self.tagMax) tags at a time.")
        }
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start ..< min(start + Self.tagMailboxMax, ids.count)])
            do {
                let _: MailboxBulkTagsResponse = try await api.patch(
                    "emails/tags",
                    body: MailboxBulkTagsBody(
                        emailIDs: chunk,
                        addTags: add.isEmpty ? nil : add,
                        removeTags: remove.isEmpty ? nil : remove
                    )
                )
            } catch {
                guard start > 0, !(error is CancellationError), !(error is RequestScopeError) else { throw error }
                throw WorkspaceIssue("Tags changed on \(start) of \(ids.count) mailboxes, then stopped. \(error.localizedDescription)")
            }
            start += Self.tagMailboxMax
        }
    }

    /// After a run, keeps only the mailboxes it did not finish, so they stay selected for another try.
    func keepSelected(_ ids: [String]) {
        let loaded = Set(accounts.map(\.id))
        let remaining = Set(ids).intersection(loaded)
        withAnimation(.snappy) {
            if remaining.isEmpty {
                isSelecting = false
                selectedIDs.removeAll()
            } else {
                selectedIDs = remaining
            }
        }
    }
}

/// A reviewed removal: what each mailbox's disconnect does, and what stays.
struct MailboxRemovalPlan: Equatable {
    var removable: [String]
    /// Bought or partner-attached, so removed elsewhere.
    var locked: [String]
    var kinds: [String: MailboxCloudDisconnect]
    /// Cloud handling couldn't be confirmed, so these are not removed.
    var unknown: [String]
    var reason: String?

    var cloudEnrolled: Int { kinds.values.filter { $0 == .cloudEnrolled }.count }
    var cloudSignIn: Int { kinds.values.filter { $0 == .cloudSignIn }.count }
    var local: Int { kinds.values.filter { $0 == .local }.count }
}

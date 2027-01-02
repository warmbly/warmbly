import SwiftUI

// MARK: - List page envelope

/// `GET /v1/unibox` envelope: `{ data, pagination { next_cursor, has_more } }`.
/// No `total`; the cursor is a plain message uuid.
private struct UniboxListPage: Codable, Sendable {
    var data: [UniboxMessage]?
    var pagination: UniboxCPagination?
}

/// `models.CPagination` — only `next_cursor` + `has_more`.
struct UniboxCPagination: Codable, Sendable {
    var nextCursor: String?
    var hasMore: Bool?

    enum CodingKeys: String, CodingKey {
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
    }
}

private struct UniboxDataEnvelope<T: Codable & Sendable>: Codable, Sendable {
    var data: [T]?
}

private struct UniboxDraftStub: Codable, Sendable {
    var id: String
}

// MARK: - Conversation list store

@MainActor
@Observable
final class UniboxStore {
    private(set) var overview: UniboxOverview?
    private(set) var messages: [UniboxMessage] = []
    private(set) var nextCursor: String?
    private(set) var hasMore = false
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var errorMessage: String?
    /// The next page failed; the end of the list offers a retry instead of spinning.
    private(set) var loadMoreError: String?
    /// Why the list is empty without asking the server (an unnarrowable search); never answered with a wider list.
    private(set) var filterNotice: String?
    /// The notice is about the campaigns asked for, not the search.
    private(set) var noticeIsCampaign = false
    private(set) var hasLoaded = false
    /// A list action that failed, for the root to show.
    var actionError: String?

    var query = ""
    var scope: UniboxScope = .inbox {
        didSet { if scope != oldValue { campaignFilter = nil } }
    }
    /// Oldest first instead of newest (`sort=oldest`).
    var oldestFirst = false
    /// Narrows the view to one campaign's conversations (`campaign_id`).
    var campaignFilter: String?
    /// Whether the server has the routes that read several campaigns and whole views; nil until one was asked.
    private(set) var readsWholeViews: Bool?
    /// A filing or snooze too large for one request, while it runs.
    private(set) var bulkProgress: UniboxBulkProgress?
    /// The list the rows on screen were read for.
    private var shownKey: String?

    /// Saved compose draft ids (`GET /v1/unibox/drafts`) as last read for `boundScope`; nil until a read answered.
    private var composeDraftIDs: Set<String>?
    /// Read by unrestricted members with inbox access, whether or not they may write now.
    var readsComposeDrafts = false

    /// Unsent drafts count (server list plus held edits); nil when unknown so no false zero shows.
    var composeDraftCount: Int? {
        guard readsComposeDrafts, let scope = boundScope, let ids = composeDraftIDs else { return nil }
        let outbox = ComposeDraftOutbox.shared
        let held = outbox.pending(for: scope.owner, origin: scope.origin, identity: scope.identity)
        let sent = outbox.sentIDs(for: scope.owner, origin: scope.origin, identity: scope.identity)
        var all = ids.subtracting(sent)
        for (id, payload) in held {
            if payload.isEmpty { all.remove(id) } else if !sent.contains(id) { all.insert(id) }
        }
        return all.count
    }

    // MARK: Social

    /// Unrestricted members with inbox access read social conversations (`GET /social/conversations`).
    var socialEligible = false
    /// `GET /social/status` is a manage_emails read; nobody else asks it.
    var readsSocialStatus = false
    /// Whether the workspace has social accounts, from `/social/status`; nil when unread or unreadable.
    private(set) var socialAccounts: Int?
    private var socialStatusRead = false
    private var socialGeneration = 0
    /// The last overview read failed, so the counts on screen (or their absence) are not known.
    private(set) var overviewUnavailable = false

    /// Unread social conversations, only when the overview carried the count; never a guessed zero.
    var socialUnread: Int? { socialEligible ? overview?.socialUnread : nil }

    /// Whether the drawer offers social conversations: known to have some, or not known not to.
    var showsSocial: Bool {
        guard socialEligible else { return false }
        if (overview?.socialUnread ?? 0) > 0 { return true }
        if let socialAccounts { return socialAccounts > 0 }
        guard let overview else { return overviewUnavailable }
        // The count is only present where the add-on runs, so it stands in for a status this member cannot read.
        return overview.socialUnread != nil
    }

    /// Reads `/social/status` once per scope for members who may; a failure leaves it unknown.
    func loadSocialStatus(_ api: APIClient, force: Bool = false) async {
        guard socialEligible, readsSocialStatus, let scope = boundScope else {
            socialAccounts = nil
            return
        }
        guard force || !socialStatusRead else { return }
        socialStatusRead = true
        socialGeneration += 1
        let gen = socialGeneration
        struct Status: Codable, Sendable {
            var available: Bool?
            var accounts: Int?
        }
        do {
            let status: Status = try await scope.run { try await api.get("social/status") }
            guard gen == socialGeneration, scope == boundScope else { return }
            withAnimation(.snappy) { socialAccounts = status.available == true ? (status.accounts ?? 0) : 0 }
        } catch {
            guard gen == socialGeneration, scope == boundScope else { return }
            socialStatusRead = false
            socialAccounts = nil
        }
    }

    /// Drawer hero stat; only fetched when the member can view analytics.
    var includeSentStats = false
    private(set) var sentToday: Int?

    /// All session categories (set by the root), used to resolve `label:`
    /// search operators to category ids.
    var knownLabels: [UniboxGroupCount] = []

    /// The member, workspace, sign-in and server everything shown was read under.
    private(set) var boundScope: UniboxActionScope?
    /// Conversations with a change in flight, so a repeated tap sends nothing twice.
    private(set) var busyThreads: Set<String> = []

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var generation = 0
    private var overviewGeneration = 0
    private var statsGeneration = 0
    private var draftsGeneration = 0

    private static let pageLimit = 50
    /// `GET /v1/analytics/accounts` returns at most this many per page.
    private static let statsPageLimit = 1000
    private static let statsMaxPages = 20

    // MARK: Derived counts

    var unreadCount: Int { overview?.unread ?? 0 }
    var allCount: Int { overview?.total ?? 0 }
    var todayCount: Int { overview?.today ?? 0 }
    var weekCount: Int { overview?.week ?? 0 }
    var awaitingCount: Int { overview?.awaitingReply ?? 0 }
    var snoozedCount: Int { overview?.snoozed ?? 0 }
    var scheduledCount: Int { overview?.scheduledPending ?? 0 }
    var mailboxes: [UniboxMailboxCount] { overview?.mailboxes ?? [] }
    var categories: [UniboxGroupCount] { overview?.categories ?? [] }
    var tags: [UniboxGroupCount] { overview?.tags ?? [] }

    func folderCount(_ folder: String) -> UniboxFolderCount? {
        overview?.folders?.first { $0.folder == folder }
    }

    /// Category ids a premade view covers, by lowercased label title.
    func viewCategoryIDs(_ view: UniboxRail.View) -> [String] {
        categories.filter { view.labels.contains(($0.title ?? "").lowercased()) }.map(\.id)
    }

    /// The sum of unread over a view's labels, like the web rail.
    func viewUnread(_ view: UniboxRail.View) -> Int {
        if view.automated { return overview?.automatedUnread ?? 0 }
        return categories.filter { view.labels.contains(($0.title ?? "").lowercased()) }.reduce(0) { $0 + ($1.unread ?? 0) }
    }

    // MARK: Binding

    /// Binds the list to one member, workspace, sign-in and server; a change drops everything read for the last one.
    func bind(_ scope: UniboxActionScope?) {
        guard scope != boundScope else { return }
        boundScope = scope
        generation += 1
        overviewGeneration += 1
        statsGeneration += 1
        draftsGeneration += 1
        socialGeneration += 1
        socialAccounts = nil
        socialStatusRead = false
        overviewUnavailable = false
        overview = nil
        messages = []
        nextCursor = nil
        hasMore = false
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
        loadMoreError = nil
        filterNotice = nil
        actionError = nil
        hasLoaded = false
        composeDraftIDs = nil
        sentToday = nil
        busyThreads = []
        campaignFilter = nil
        // Campaign ids mean nothing in another workspace.
        if self.scope.decidesCampaign { self.scope = .inbox }
        readsWholeViews = nil
        bulkProgress = nil
        shownKey = nil
    }

    // MARK: Query building

    private enum Plan {
        case request([String: String?])
        /// Nothing can match; the notice says why and how to widen it.
        case nothing(String)
    }

    /// Scope + search -> `GET /v1/unibox` params; the server ORs ids per filter, so terms intersect here and an empty one shows nothing.
    private func plan(cursor: String?) -> Plan {
        var params: [String: String?] = ["limit": String(Self.pageLimit)]
        let campaigns = askedCampaigns
        if let first = campaigns.first {
            params["campaign_id"] = first
            if campaigns.count > 1 { params["campaign_ids"] = campaigns.joined(separator: ",") }
        }
        if let cursor { params["cursor"] = cursor }
        var scopeCategories: [String]?
        var scopeMailbox: String?

        switch scope {
        case .all:
            params["include_archived"] = "true"
        case .unread:
            params["unseen"] = "true"
            params["automated"] = "false"
        case .today:
            params["since"] = UniboxFormat.dayStart(daysBack: 0)
            params["automated"] = "false"
        case .week:
            params["since"] = UniboxFormat.dayStart(daysBack: 6)
            params["automated"] = "false"
        case .awaiting:
            params["awaiting_reply"] = "true"
        case .agentDrafts:
            params["agent_drafts"] = "true"
        case .snoozed:
            params["snoozed"] = "true"
        case .scheduled:
            break // handled by the scheduled screen, not the list query
        case .uncategorized:
            params["uncategorized"] = "true"
        case let .folder(folder):
            params["folder"] = folder
            if folder == "inbox" { params["automated"] = "false" }
        case let .mailbox(id, _):
            scopeMailbox = id
            params["email_ids"] = id
            params["automated"] = "false"
        case let .tag(id, _):
            // The server resolves the tag to the workspace's mailboxes carrying it.
            params["tag_ids"] = id
            params["automated"] = "false"
        case let .category(id, _, _):
            scopeCategories = [id]
            params["category_ids"] = id
        case let .view(id):
            if let view = UniboxRail.views.first(where: { $0.id == id }) {
                if view.automated {
                    params["automated"] = "true"
                } else {
                    let ids = viewCategoryIDs(view)
                    guard !ids.isEmpty else { return .nothing("No conversation carries these labels yet.") }
                    scopeCategories = ids
                    params["category_ids"] = ids.joined(separator: ",")
                    params["automated"] = "false"
                }
            }
        case .campaignSet, .outsideCampaigns:
            params["folder"] = "inbox"
            params["automated"] = "false"
        }

        let parsed = UniboxQueryParser.parse(query)
        if !parsed.text.isEmpty, parsed.subject != nil {
            return .nothing("Search with free text or subject:, not both. Either one also matches the message body and the people on it.")
        }
        // The free-text param is named `subject`, but the server matches subject, preview, body and people.
        if !parsed.text.isEmpty { params["subject"] = parsed.text }
        if let subject = parsed.subject { params["subject"] = subject }
        if let from = parsed.from { params["from"] = from }
        if let address = parsed.address { params["address"] = address }
        if parsed.unread, parsed.read { return .nothing("is:read and is:unread can't both match.") }
        if parsed.unread { params["unseen"] = "true" }
        if parsed.read {
            if case .unread = scope { return .nothing("This view only shows unread conversations. Open All mail to search read ones.") }
            params["unseen"] = nil
            params["read_state"] = "read"
        }
        if parsed.snoozed { params["snoozed"] = "true" }
        if parsed.awaiting { params["awaiting_reply"] = "true" }
        if parsed.uncategorized { params["uncategorized"] = "true" }
        if parsed.oldestFirst || oldestFirst { params["sort"] = "oldest" }
        if let after = parsed.after {
            guard let since = UniboxFormat.dayBoundary(after, endOfDay: false) else {
                return .nothing("after: needs a date like 2026-01-31.")
            }
            params["since"] = since
        }
        if let before = parsed.before {
            guard let until = UniboxFormat.dayBoundary(before, endOfDay: true) else {
                return .nothing("before: needs a date like 2026-12-31.")
            }
            params["until"] = until
        }

        if !parsed.labelNames.isEmpty {
            let names = Array(Set(parsed.labelNames))
            guard names.count == 1, let name = names.first else {
                return .nothing("Search one label at a time; a conversation matches any listed label, which is wider than you asked.")
            }
            let pool = knownLabels.isEmpty ? categories : knownLabels
            let exact = pool.filter { ($0.title ?? "").lowercased() == name }
            let matches = exact.isEmpty ? pool.filter { ($0.title ?? "").lowercased().hasPrefix(name) } : exact
            guard !matches.isEmpty else { return .nothing("No label named \"\(name)\".") }
            var ids = matches.map(\.id)
            if let scopeCategories {
                ids = ids.filter(scopeCategories.contains)
                guard !ids.isEmpty else { return .nothing("label:\(name) isn't part of this view. Open All mail to search that label.") }
            }
            params["category_ids"] = ids.joined(separator: ",")
        }
        if !parsed.mailboxTerms.isEmpty {
            // Every term must describe the mailbox: each narrows the last.
            var ids = Set(mailboxes.map(\.id))
            for term in parsed.mailboxTerms {
                ids = ids.filter { id in
                    guard let mailbox = mailboxes.first(where: { $0.id == id }) else { return false }
                    return (mailbox.email ?? "").lowercased().contains(term) || (mailbox.name ?? "").lowercased().contains(term)
                }
            }
            guard !ids.isEmpty else {
                return .nothing("No mailbox you can see matches \"\(parsed.mailboxTerms.joined(separator: " "))\".")
            }
            if let scopeMailbox {
                guard ids.contains(scopeMailbox) else { return .nothing("That mailbox isn't the one this view shows.") }
                ids = [scopeMailbox]
            }
            params["email_ids"] = ids.sorted().joined(separator: ",")
        }
        return .request(params)
    }

    /// The campaigns the list is narrowed to, by the view or by the filter.
    private var askedCampaigns: [String] {
        let picked = scope.pickedCampaigns
        if !picked.isEmpty { return picked }
        guard !scope.decidesCampaign, let campaignFilter else { return [] }
        return [campaignFilter]
    }

    /// An older server refuses this path instead of ignoring the filter.
    private var listPath: String {
        scope == .outsideCampaigns ? "unibox/outside-campaigns" : "unibox"
    }

    /// Identity of the exact list asked for: view, search, filter and order.
    var listKey: String {
        [scope.key, query.trimmingCharacters(in: .whitespaces), campaignFilter ?? "", oldestFirst ? "oldest" : "newest"]
            .joined(separator: "\u{1F}")
    }

    /// Whether the list shows less than its view holds.
    var isNarrowed: Bool { isSearching || (campaignFilter != nil && !scope.decidesCampaign) }

    /// Asked once per server: a route that arrived together with combining campaigns and whole-view ids.
    private func checkWholeViews(_ api: APIClient, scope: UniboxActionScope) async throws -> Bool {
        if let readsWholeViews { return readsWholeViews }
        let found: Bool
        do {
            let _: UniboxThreadIDPage = try await scope.run { try await api.get("unibox/thread-ids", query: ["limit": "1"]) }
            found = true
        } catch where UniboxOptionalRoute.isUnavailable(error) {
            found = false
        }
        if scope == boundScope { readsWholeViews = found }
        return found
    }

    /// Why this server can't answer the campaigns asked for; nil when `page` is what was asked.
    private func campaignRefusal(_ page: UniboxListPage, _ api: APIClient, scope: UniboxActionScope) async throws -> String? {
        let rows = page.data ?? []
        guard !askedCampaigns.isEmpty, !rows.isEmpty, rows.allSatisfy({ $0.campaignID == nil }) else { return nil }
        // Every filtered row names its campaign, so rows without one came from a server that skipped the filter.
        return try await checkWholeViews(api, scope: scope) ? nil : "This server can't filter by campaign yet. Update it to use campaign views."
    }

    /// Reads the first page, or why it can't be shown as asked.
    private func firstPage(_ api: APIClient, params: [String: String?], scope: UniboxActionScope) async throws -> Result<UniboxListPage, UniboxListRefusal> {
        let path = listPath
        let campaigns = askedCampaigns
        if campaigns.count > 1, try await !checkWholeViews(api, scope: scope) {
            return .failure(UniboxListRefusal(notice: "This server can't combine campaigns yet. Open one at a time."))
        }
        do {
            let page: UniboxListPage = try await scope.run { try await api.get(path, query: params) }
            if let notice = try await campaignRefusal(page, api, scope: scope) { return .failure(UniboxListRefusal(notice: notice)) }
            return .success(page)
        } catch where path != "unibox" && UniboxOptionalRoute.isMissing(error) {
            return .failure(UniboxListRefusal(notice: "This server can't show mail outside campaigns yet. Update it to use this view."))
        } catch let APIError.server(status, _) where status == 404 && !campaigns.isEmpty {
            return .failure(UniboxListRefusal(notice: campaigns.count == 1
                ? "That campaign was deleted, or you can no longer open it."
                : "One of these campaigns was deleted, or you can no longer open it."))
        }
    }

    /// Every conversation the current list holds, loaded or not, up to what one selection may hold.
    func wholeView(_ api: APIClient) async throws -> UniboxWholeView {
        guard let scope = boundScope, case let .request(list) = plan(cursor: nil) else { throw RequestScopeError.workspaceChanged }
        var params = list
        params["limit"] = String(UniboxWholeView.max)
        if self.scope == .outsideCampaigns { params["no_campaign"] = "true" }
        let request = params
        let key = listKey
        do {
            let page: UniboxThreadIDPage = try await scope.run { try await api.get("unibox/thread-ids", query: request) }
            guard scope == boundScope else { throw RequestScopeError.workspaceChanged }
            readsWholeViews = true
            var seen: Set<String> = []
            let ids = (page.data ?? []).filter { seen.insert($0).inserted }
            return UniboxWholeView(listKey: key, ids: Array(ids.prefix(UniboxWholeView.max)),
                                   capped: ids.count > UniboxWholeView.max || page.pagination?.hasMore == true)
        } catch where UniboxOptionalRoute.isUnavailable(error) {
            if scope == boundScope { readsWholeViews = false }
            throw error
        }
    }

    // MARK: Loading

    /// Counts, applied only for the scope and the newest request that read them; the tab badge reads its own count.
    func refreshOverview(_ api: APIClient, badges: AppBadges? = nil) async {
        guard let scope = boundScope else { return }
        badges?.refreshUnibox()
        overviewGeneration += 1
        let gen = overviewGeneration
        let read: UniboxOverview?
        do {
            read = try await scope.run { try await api.get("unibox/overview") }
        } catch {
            if gen == overviewGeneration, scope == boundScope, !(error is CancellationError) { overviewUnavailable = true }
            return
        }
        guard let fresh = read, gen == overviewGeneration, scope == boundScope else { return }
        overviewUnavailable = false
        overview = fresh
    }

    /// Reads only the draft ids for the drawer count; writing held edits is the Drafts screen's job.
    func loadComposeDrafts(_ api: APIClient) async {
        // The list is not on a restricted member's routes; the drawer offers it to nobody else.
        guard readsComposeDrafts, let scope = boundScope else {
            composeDraftIDs = nil
            return
        }
        draftsGeneration += 1
        let gen = draftsGeneration
        do {
            let envelope: UniboxDataEnvelope<UniboxDraftStub> = try await scope.run { try await api.get("unibox/drafts") }
            guard gen == draftsGeneration, scope == boundScope else { return }
            withAnimation(.snappy) { composeDraftIDs = Set((envelope.data ?? []).map(\.id)) }
        } catch is CancellationError {
            return
        } catch {
            // Unknown, not zero: the row stays and its count is left off.
            guard gen == draftsGeneration, scope == boundScope else { return }
            composeDraftIDs = nil
        }
    }

    /// A server-confirmed read change from the thread screen: the row updates in place and the counts are read again.
    func applyThreadSeen(_ threadKey: String, unread: Bool, scope: UniboxActionScope, api: APIClient, badges: AppBadges) async {
        guard scope == boundScope else { return }
        withAnimation(.snappy) {
            for index in messages.indices where messages[index].threadKey == threadKey {
                messages[index].seen = !unread
                messages[index].hasUnread = unread
            }
        }
        await refreshOverview(api, badges: badges)
    }

    /// `PATCH /v1/unibox/seen` for a whole folder; the server refuses members limited to some mailboxes, so callers hide it.
    func markFolderRead(_ api: APIClient, folder: String, badges: AppBadges) async {
        guard let scope = boundScope else { return }
        do {
            let body = try APIClient.encoder.encode(UniboxMarkSeenRequest(emailIDs: [], seen: true, folder: folder))
            let _: WorkspaceValue = try await scope.run { try await api.request(.patch, "unibox/seen", bodyData: body) }
        } catch {
            // An unanswered request may still have landed, so the badge is read again either way.
            if scope == boundScope { badges.refreshUnibox() }
            if scope == boundScope { actionError = "Couldn't mark \(UniboxRail.folderTitle(folder)) read. \(error.localizedDescription)" }
            return
        }
        guard scope == boundScope else { return }
        if case .folder(folder) = self.scope {
            withAnimation(.snappy) {
                for index in messages.indices {
                    messages[index].seen = true
                    messages[index].hasUnread = false
                }
            }
        }
        await refreshOverview(api, badges: badges)
    }

    /// Today's campaign + warmup sends across every page of `GET /v1/analytics/accounts`; hidden unless every page was read.
    func loadSentStats(_ api: APIClient) async {
        guard includeSentStats, let scope = boundScope else {
            sentToday = nil
            return
        }
        statsGeneration += 1
        let gen = statsGeneration
        var total = 0
        var cursor: String?
        var complete = false
        for _ in 0 ..< Self.statsMaxPages {
            var query: [String: String?] = ["limit": String(Self.statsPageLimit)]
            if let cursor { query["cursor"] = cursor }
            let request = query
            guard let page: ListResponse<AccountAnalytics> = try? await scope.run({ try await api.get("analytics/accounts", query: request) }),
                  gen == statsGeneration, scope == boundScope else { return }
            total += page.data.reduce(0) { $0 + ($1.dailyUsage?.campaignSent ?? 0) + ($1.dailyUsage?.warmupSent ?? 0) }
            guard page.pagination?.hasMore == true, let next = page.pagination?.nextCursor, !next.isEmpty else {
                complete = true
                break
            }
            cursor = next
        }
        guard gen == statsGeneration, scope == boundScope else { return }
        withAnimation(.snappy) { sentToday = complete ? total : nil }
    }

    func load(_ api: APIClient, badges: AppBadges) async {
        guard let scope = boundScope else { return }
        generation += 1
        let gen = generation
        isLoading = true
        if !hasLoaded { errorMessage = nil }
        // A server may have been updated since it last refused.
        if readsWholeViews == false { readsWholeViews = nil }

        // Views and mailbox terms resolve against the overview, so it comes first.
        await refreshOverview(api, badges: badges)
        guard gen == generation, scope == boundScope else { return }
        Task { await loadSentStats(api) }
        Task { await loadComposeDrafts(api) }
        Task { await loadSocialStatus(api) }

        let key = listKey
        switch plan(cursor: nil) {
        case let .nothing(notice):
            showNothing(notice, key: key)
        case let .request(params):
            do {
                let answer = try await firstPage(api, params: params, scope: scope)
                guard gen == generation, scope == boundScope else { return }
                let page: UniboxListPage
                switch answer {
                case let .success(read): page = read
                case let .failure(refusal):
                    showNothing(refusal.notice, key: key, campaign: true)
                    return
                }
                shownKey = key
                withAnimation(.snappy) {
                    messages = page.data ?? []
                    nextCursor = page.pagination?.nextCursor
                    hasMore = page.pagination?.hasMore ?? false
                }
                filterNotice = nil
                errorMessage = nil
                loadMoreError = nil
                hasLoaded = true
                isLoading = false
            } catch {
                guard gen == generation, scope == boundScope else { return }
                // Rows read for another view never stand in for the one that failed.
                if shownKey != key {
                    messages = []
                    nextCursor = nil
                    hasMore = false
                    filterNotice = nil
                }
                errorMessage = error.localizedDescription
                isLoading = false
            }
        }
    }

    private func showNothing(_ notice: String, key: String, campaign: Bool = false) {
        noticeIsCampaign = campaign
        withAnimation(.snappy) {
            messages = []
            nextCursor = nil
            hasMore = false
        }
        shownKey = key
        filterNotice = notice
        errorMessage = nil
        loadMoreError = nil
        hasLoaded = true
        isLoading = false
    }

    func loadMore(_ api: APIClient) async {
        guard hasMore, !isLoadingMore, let cursor = nextCursor, let scope = boundScope,
              shownKey == listKey, case let .request(params) = plan(cursor: cursor) else { return }
        let gen = generation
        let path = listPath
        isLoadingMore = true
        loadMoreError = nil
        defer { isLoadingMore = false }
        do {
            let page: UniboxListPage = try await scope.run { try await api.get(path, query: params) }
            guard gen == generation, scope == boundScope else { return }
            let fresh = (page.data ?? []).filter { new in !messages.contains(where: { $0.threadKey == new.threadKey }) }
            withAnimation(.snappy) {
                messages.append(contentsOf: fresh)
                nextCursor = page.pagination?.nextCursor
                hasMore = page.pagination?.hasMore ?? false
            }
        } catch {
            guard gen == generation, scope == boundScope else { return }
            loadMoreError = error.localizedDescription
        }
    }

    // MARK: Bulk actions

    /// Claims the conversations not already changing, so a repeated tap or a second menu sends nothing twice.
    private func claim(_ threadKeys: [String]) -> [String] {
        var seen: Set<String> = []
        let keys = threadKeys.filter { !busyThreads.contains($0) && seen.insert($0).inserted }
        busyThreads.formUnion(keys)
        return keys
    }

    /// Sends `keys` in batches under the bound scope; the first refusal stops the rest and is reported.
    private func inBatches(_ keys: [String], size: Int = UniboxBulk.max, doing: String,
                           _ send: ([String]) async throws -> Void) async -> UniboxBulkResult {
        var result = UniboxBulkResult()
        let scope = boundScope
        if keys.count > size { bulkProgress = UniboxBulkProgress(verb: doing, done: 0, total: keys.count) }
        defer { if scope == boundScope, keys.count > size { bulkProgress = nil } }
        for chunk in UniboxBulk.chunks(keys, size: size) {
            do {
                try await send(chunk)
                result.done += chunk
                if scope == boundScope, keys.count > size { bulkProgress?.done = result.done.count }
            } catch {
                result.remaining = Array(keys.dropFirst(result.done.count))
                result.error = error.localizedDescription
                break
            }
        }
        return result
    }

    private func scopeMissing(_ keys: [String]) -> UniboxBulkResult {
        UniboxBulkResult(remaining: keys, error: RequestScopeError.workspaceChanged.localizedDescription)
    }

    /// Read/unread for whole conversations (`thread_ids`), optimistic; what was refused is put back.
    func setSeen(_ api: APIClient, threadKeys: [String], seen: Bool, badges: AppBadges) async -> UniboxBulkResult {
        guard let scope = boundScope else { return scopeMissing(threadKeys) }
        let keys = claim(threadKeys)
        guard !keys.isEmpty else { return UniboxBulkResult() }
        defer { busyThreads.subtract(keys) }
        let changing = Set(keys)
        let previous = Dictionary(messages.filter { changing.contains($0.threadKey) }.map { ($0.threadKey, ($0.seen, $0.hasUnread)) },
                                  uniquingKeysWith: { first, _ in first })
        withAnimation(.snappy) {
            for index in messages.indices where changing.contains(messages[index].threadKey) {
                messages[index].seen = seen
                messages[index].hasUnread = !seen
            }
        }
        let result = await inBatches(keys, doing: seen ? "Marking read" : "Marking unread") { chunk in
            let body = try APIClient.encoder.encode(UniboxSeenRequest(threadIDs: chunk, seen: seen))
            let _: WorkspaceValue = try await scope.run { try await api.request(.patch, "unibox/seen", bodyData: body) }
        }
        guard scope == boundScope else { return result }
        if !result.remaining.isEmpty {
            let refused = Set(result.remaining)
            withAnimation(.snappy) {
                for index in messages.indices {
                    let key = messages[index].threadKey
                    guard refused.contains(key), let old = previous[key] else { continue }
                    messages[index].seen = old.0
                    messages[index].hasUnread = old.1
                }
            }
        }
        await refreshOverview(api, badges: badges)
        return result
    }

    /// Files whole conversations (`PATCH /v1/unibox/folder`); refused rows come back where they were.
    func file(_ api: APIClient, threadKeys: [String], folder: UniboxFilingFolder, badges: AppBadges) async -> UniboxBulkResult {
        guard let scope = boundScope else { return scopeMissing(threadKeys) }
        let keys = claim(threadKeys)
        guard !keys.isEmpty else { return UniboxBulkResult() }
        defer { busyThreads.subtract(keys) }
        let removed = folder.stillShown(in: self.scope) ? [] : takeRows(keys)
        let result = await inBatches(keys, doing: folder.doing) { chunk in
            let body = try APIClient.encoder.encode(UniboxMoveFolderRequest(threadIDs: chunk, folder: folder.rawValue))
            let _: WorkspaceValue = try await scope.run { try await api.request(.patch, "unibox/folder", bodyData: body) }
        }
        guard scope == boundScope else { return result }
        // A reload during a long run can bring rows back that were filed after it read them.
        if !folder.stillShown(in: self.scope) { _ = takeRows(result.done) }
        restoreRows(removed, keeping: result.remaining)
        await refreshOverview(api, badges: badges)
        return result
    }

    /// Snoozes conversations in one request per batch (`thread_ids`); they leave every list but Snoozed.
    func snooze(_ api: APIClient, threadKeys: [String], until: Date, badges: AppBadges) async -> UniboxBulkResult {
        guard let scope = boundScope else { return scopeMissing(threadKeys) }
        let keys = claim(threadKeys)
        guard !keys.isEmpty else { return UniboxBulkResult() }
        defer { busyThreads.subtract(keys) }
        let removed = self.scope == .snoozed ? [] : takeRows(keys)
        let result = await inBatches(keys, doing: "Snoozing") { chunk in
            let body = try APIClient.encoder.encode(UniboxBulkSnoozeRequest(threadIDs: chunk, snoozedUntil: until))
            let _: WorkspaceValue = try await scope.run { try await api.request(.post, "unibox/snooze", bodyData: body) }
        }
        guard scope == boundScope else { return result }
        restoreRows(removed, keeping: result.remaining)
        await refreshOverview(api, badges: badges)
        return result
    }

    /// Wakes the caller's snoozes; thread ids travel in the query, so the batches are smaller.
    func unsnooze(_ api: APIClient, threadKeys: [String], badges: AppBadges) async -> UniboxBulkResult {
        guard let scope = boundScope else { return scopeMissing(threadKeys) }
        let keys = claim(threadKeys)
        guard !keys.isEmpty else { return UniboxBulkResult() }
        defer { busyThreads.subtract(keys) }
        let removed = self.scope == .snoozed ? takeRows(keys) : []
        let result = await inBatches(keys, size: UniboxBulk.queryMax, doing: "Unsnoozing") { chunk in
            let joined = chunk.joined(separator: ",")
            let _: WorkspaceValue = try await scope.run { try await api.request(.delete, "unibox/snooze", query: ["thread_id": joined]) }
        }
        guard scope == boundScope else { return result }
        restoreRows(removed, keeping: result.remaining)
        await refreshOverview(api, badges: badges)
        return result
    }

    /// Removes the loaded rows of `keys`, remembering where each sat.
    private func takeRows(_ keys: [String]) -> [(Int, UniboxMessage)] {
        let leaving = Set(keys)
        let taken = messages.enumerated().filter { leaving.contains($0.element.threadKey) }.map { ($0.offset, $0.element) }
        withAnimation(.snappy) { messages.removeAll { leaving.contains($0.threadKey) } }
        return taken
    }

    /// Puts back the rows whose change was refused, at their old places.
    private func restoreRows(_ removed: [(Int, UniboxMessage)], keeping keys: [String]) {
        let refused = Set(keys)
        let back = removed.filter { entry in
            refused.contains(entry.1.threadKey) && !messages.contains(where: { $0.threadKey == entry.1.threadKey })
        }
        guard !back.isEmpty else { return }
        withAnimation(.snappy) {
            for (index, row) in back.sorted(by: { $0.0 < $1.0 }) {
                messages.insert(row, at: min(index, messages.count))
            }
        }
    }

    /// Optimistically drop a row that no longer belongs in the current scope.
    func removeLocal(threadKey: String) {
        withAnimation(.snappy) {
            messages.removeAll { $0.threadKey == threadKey }
        }
    }

    // MARK: Labels

    /// Shows labels the server reported for a thread on every loaded row of it, only in the scope they were read in.
    func updateLocalLabels(threadKey: String, labels: [UniboxLabel], scope: UniboxActionScope) {
        guard scope == boundScope else { return }
        withAnimation(.snappy) {
            for index in messages.indices where messages[index].threadKey == threadKey {
                messages[index].labels = labels
            }
        }
    }
}

// MARK: - Thread store

@MainActor
@Observable
final class UniboxThreadStore {
    let thread: UniboxThread

    private(set) var messages: [UniboxMessage] = []
    private(set) var labels: [UniboxLabel] = []
    private(set) var bodies: [String: UniboxMessageDetail] = [:]
    private(set) var scheduled: [ScheduledSend] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false
    private(set) var didMarkSeen = false
    /// The thread holds more messages than the pages read so far, so its newest are not shown yet.
    private(set) var truncated = false
    /// Where the next page starts (`next_cursor` of the last page read); nil once the thread is read to its end.
    private(set) var nextCursor: String?
    /// Pages read so far; a refresh re-reads at least this many so a continued conversation keeps its length.
    private(set) var pagesLoaded = 0
    private(set) var isLoadingMore = false
    /// Why the last "Continue loading" stopped: a failed request, or a page that repeated what was shown.
    private(set) var loadMoreError: String?
    /// When the caller's own snooze of this conversation wakes it; nil when it is not snoozed for them.
    private(set) var snoozedUntil: Date?
    /// Messages whose read state is being changed, so a second tap waits for the first answer.
    private(set) var seenInFlight: Set<String> = []
    /// Bumped after the server confirms a read-state change, so the list beside it can follow.
    private(set) var seenRevision = 0
    /// Off for a read-only member: opening a thread then marks nothing seen.
    var marksSeen = true

    /// Expansion + measured body heights live here, not in row `@State`, so
    /// LazyVStack recycling can't silently collapse a message or lose its height.
    var expandedIDs: Set<String> = []
    var bodyHeights: [String: CGFloat] = [:]

    /// The member, workspace, sign-in and server every request runs under; answers from any other are dropped.
    private(set) var boundScope: UniboxActionScope?
    private var generation = 0
    /// The latest request per resource, so an earlier answer arriving late never overwrites a newer one.
    private var requestSeq: [String: Int] = [:]
    /// Marked unread here on purpose: opening never reads these back.
    private var keptUnread: Set<String> = []
    /// The open-marks-read request, which a per-message toggle waits for so their order is the member's.
    private var autoSeen: Task<Void, Never>?

    /// `GET /unibox/thread` serves up to 500 a page, oldest first; a longer thread says what it left out.
    private static let maxPages = 4
    /// Bodies warmed ahead of a tap; older ones load when expanded.
    private static let prefetchLimit = 40

    init(thread: UniboxThread) {
        self.thread = thread
    }

    var subject: String {
        if let subject = thread.subject, !subject.isEmpty { return subject }
        return messages.first?.subject ?? "Conversation"
    }

    /// Sending mailbox for a reply: the receiving account of the newest message.
    var replyAccountID: String? {
        thread.mailboxID ?? messages.last?.emailID ?? messages.first?.emailID
    }

    var replyAccountEmail: String? {
        thread.mailboxEmail ?? messages.last?.recipientBare
    }

    /// The other party's address, for prefilling the reply `to`.
    var counterpartyAddress: String? {
        messages.last(where: { !($0.senderBare.isEmpty) })?.senderBare
            ?? messages.first?.senderBare
    }

    /// The outside party for the contact panel, picked like the dashboard's CRM panel: first foreign sender, else first recipient.
    var contactAddress: String? {
        let own = (thread.mailboxEmail ?? "").lowercased()
        let isOwn: (String) -> Bool = { !own.isEmpty && $0.lowercased() == own }
        if !own.isEmpty {
            if let from = messages.first(where: { !$0.senderBare.isEmpty && !isOwn($0.senderBare) })?.senderBare { return from }
            if let to = messages.first(where: { isOwn($0.senderBare) && !$0.recipientBare.isEmpty && !isOwn($0.recipientBare) })?.recipientBare {
                return to
            }
        }
        return counterpartyAddress
    }

    /// Whether the outside party wrote in this conversation, rather than only being written to.
    var counterpartyWrote: Bool {
        guard let address = contactAddress?.lowercased() else { return false }
        return messages.contains { $0.senderBare.lowercased() == address }
    }

    var latestMessageIDHeader: String? {
        bodies[messages.last?.id ?? ""]?.messageID
    }

    /// Any message here still unread, as the list shows the conversation.
    var hasUnread: Bool { messages.contains { $0.seen == false } }

    /// The newest message once every page is read; nil before, so "reply to the latest" never answers an older one.
    var newestMessage: UniboxMessage? {
        guard hasLoaded, !truncated else { return nil }
        return messages.last
    }

    // MARK: Scope

    /// Binds later requests to `scope`; a different one starts empty, with nothing from the last shown, counted or acted on.
    func bind(_ scope: UniboxActionScope?) {
        guard scope != boundScope else { return }
        boundScope = scope
        generation += 1
        autoSeen?.cancel()
        autoSeen = nil
        messages = []
        labels = []
        bodies = [:]
        scheduled = []
        snoozedUntil = nil
        isLoading = false
        errorMessage = nil
        hasLoaded = false
        didMarkSeen = false
        truncated = false
        nextCursor = nil
        pagesLoaded = 0
        isLoadingMore = false
        loadMoreError = nil
        keptUnread = []
        seenInFlight = []
        expandedIDs = []
        bodyHeights = [:]
    }

    private func begin(_ resource: String) -> Int {
        let next = (requestSeq[resource] ?? 0) + 1
        requestSeq[resource] = next
        return next
    }

    private func isLatest(_ resource: String, _ seq: Int, _ scope: UniboxActionScope) -> Bool {
        requestSeq[resource] == seq && scope == boundScope
    }

    /// The scope to act in, or the refusal that explains why nothing was sent.
    private func actingScope() throws -> UniboxActionScope {
        guard let boundScope else { throw RequestScopeError.workspaceChanged }
        return boundScope
    }

    // MARK: Loading

    func load(_ api: APIClient) async {
        guard let scope = boundScope else { return }
        generation += 1
        let gen = generation
        isLoading = true
        // A continuation still on its way belongs to the read this one replaces.
        isLoadingMore = false
        if !hasLoaded { errorMessage = nil }
        do {
            var rows: [UniboxMessage] = []
            var seenIDs: Set<String> = []
            var cursor: String?
            var pages = 0
            var more = false
            // A refresh re-reads every page the member continued into, so the newest they reached stay shown.
            let budget = Swift.max(Self.maxPages, pagesLoaded)
            repeat {
                let page = try await readPage(api, scope: scope, cursor: cursor)
                guard gen == generation, scope == boundScope else { return }
                let fresh = (page.data ?? []).filter { seenIDs.insert($0.id).inserted }
                rows += fresh
                pages += 1
                let next = page.pagination?.nextCursor
                more = page.pagination?.hasMore == true && next?.isEmpty == false
                // A cursor that does not move, or a page with nothing new, would read the same rows forever.
                if more, next == cursor || fresh.isEmpty { more = false }
                cursor = next
            } while more && pages < budget
            truncated = more
            nextCursor = more ? cursor : nil
            pagesLoaded = pages
            if gen == generation { loadMoreError = nil }
            // A toggle still in flight keeps the state the member chose until its answer.
            for index in rows.indices where seenInFlight.contains(rows[index].id) {
                rows[index].seen = messages.first { $0.id == rows[index].id }?.seen ?? rows[index].seen
            }
            withAnimation(.snappy) { messages = rows }
            // Open on the newest message, like a mail client.
            if expandedIDs.isEmpty, let last = rows.last?.id {
                expandedIDs.insert(last)
            }
            errorMessage = nil
            hasLoaded = true
            isLoading = false
            markSeenOnOpen(api, scope: scope, rows: rows)
            async let labels: Void = loadLabels(api)
            async let scheduled: Void = loadScheduled(api)
            async let snooze: Void = loadSnooze(api)
            _ = await (labels, scheduled, snooze)
            guard gen == generation, scope == boundScope else { return }
            await prefetchBodies(api)
        } catch {
            guard gen == generation, scope == boundScope else { return }
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    /// One `GET /unibox/thread` page (500, oldest first), read strictly after `cursor`.
    private func readPage(_ api: APIClient, scope: UniboxActionScope, cursor: String?) async throws -> UniboxListPage {
        var query: [String: String?] = ["thread_id": thread.key]
        if let mailboxID = thread.mailboxID { query["email_id"] = mailboxID }
        if let cursor { query["cursor"] = cursor }
        return try await scope.run { try await api.get("unibox/thread", query: query) }
    }

    /// "Continue loading": appends the next page below without moving the reader; a repeated page or stuck cursor stops with an explanation.
    func loadMore(_ api: APIClient) async {
        guard truncated, let cursor = nextCursor, !isLoadingMore, !isLoading, let scope = boundScope else { return }
        let gen = generation
        isLoadingMore = true
        loadMoreError = nil
        defer { if gen == generation, scope == boundScope { isLoadingMore = false } }
        do {
            let page = try await readPage(api, scope: scope, cursor: cursor)
            // A refresh or another workspace took over while this page was on its way.
            guard gen == generation, scope == boundScope, cursor == nextCursor else { return }
            let known = Set(messages.map(\.id))
            let fresh = (page.data ?? []).filter { !known.contains($0.id) }
            let next = page.pagination?.nextCursor
            let more = page.pagination?.hasMore == true && next?.isEmpty == false
            if more, next == cursor || fresh.isEmpty {
                loadMoreError = "The server sent back messages already shown, so loading stopped here. Refresh the conversation to read it again."
                return
            }
            withAnimation(.snappy) { messages += fresh }
            pagesLoaded += 1
            truncated = more
            nextCursor = more ? next : nil
            // Continued pages are left as they are: only the opening marks what it shows read.
        } catch is CancellationError {
            return
        } catch {
            guard gen == generation, scope == boundScope else { return }
            loadMoreError = error.localizedDescription
        }
    }

    /// Loads the chosen message in full on demand; throws if unreadable so the composer never opens without its headers.
    func requireBody(_ api: APIClient, messageID: String) async throws -> UniboxMessageDetail {
        if let detail = bodies[messageID] { return detail }
        let scope = try actingScope()
        let detail: UniboxMessageDetail = try await scope.run { try await api.get("unibox/\(messageID)") }
        guard scope == boundScope else { throw RequestScopeError.workspaceChanged }
        if messages.contains(where: { $0.id == messageID }) { bodies[messageID] = detail }
        return detail
    }

    func loadLabels(_ api: APIClient) async {
        guard let scope = boundScope else { return }
        let seq = begin("labels")
        let envelope: UniboxDataEnvelope<UniboxLabel>? = try? await scope.run {
            try await api.get("unibox/thread/labels", query: ["thread_id": thread.key])
        }
        guard isLatest("labels", seq, scope), let data = envelope?.data else { return }
        labels = data
    }

    func loadScheduled(_ api: APIClient) async {
        guard let scope = boundScope else { return }
        let seq = begin("scheduled")
        let envelope: UniboxDataEnvelope<ScheduledSend>? = try? await scope.run {
            try await api.get("unibox/scheduled", query: ["thread_id": thread.key])
        }
        guard isLatest("scheduled", seq, scope), let data = envelope?.data else { return }
        scheduled = data
    }

    /// The caller's own snooze (`GET /unibox/snoozes`, per member); a failed read keeps what was shown.
    func loadSnooze(_ api: APIClient) async {
        guard let scope = boundScope else { return }
        let seq = begin("snooze")
        guard let envelope: UniboxDataEnvelope<UniboxSnooze> = try? await scope.run({ try await api.get("unibox/snoozes") }),
              isLatest("snooze", seq, scope) else { return }
        let now = Date()
        snoozedUntil = envelope.data?
            .filter { $0.threadID == thread.key }
            .compactMap(\.snoozedUntil)
            .filter { $0 > now }
            .max()
    }

    /// Fetch the full HTML body for one message (`GET /v1/unibox/:id`), lazily.
    func loadBody(_ api: APIClient, messageID: String) async {
        guard bodies[messageID] == nil, let scope = boundScope else { return }
        let detail: UniboxMessageDetail? = try? await scope.run { try await api.get("unibox/\(messageID)") }
        guard let detail, scope == boundScope, messages.contains(where: { $0.id == messageID }) else { return }
        bodies[messageID] = detail
    }

    /// Sequentially prefetches the newest missing bodies so expansion is instant and "Replying to" references resolve.
    func prefetchBodies(_ api: APIClient) async {
        guard let scope = boundScope else { return }
        for id in messages.suffix(Self.prefetchLimit).map(\.id).reversed() where bodies[id] == nil {
            guard scope == boundScope, !Task.isCancelled else { return }
            await loadBody(api, messageID: id)
        }
    }

    /// Resolves which earlier message this one replied to: exact `In-Reply-To`
    /// header match when the bodies are loaded, chronological neighbor otherwise.
    func repliedToMessage(before index: Int) -> UniboxMessage? {
        guard index > 0, messages.indices.contains(index) else { return nil }
        if let headers = bodies[messages[index].id]?.inReplyTo {
            for header in headers {
                if let match = messages.first(where: {
                    $0.id != messages[index].id && bodies[$0.id]?.messageID == header
                }) {
                    return match
                }
            }
        }
        return messages[index - 1]
    }

    // MARK: Seen

    /// Marks the shown unread messages read once per opening; ones marked unread here stay, and dots clear after the server agrees.
    private func markSeenOnOpen(_ api: APIClient, scope: UniboxActionScope, rows: [UniboxMessage]) {
        guard marksSeen, !didMarkSeen, autoSeen == nil else { return }
        let unseen = rows.filter { $0.seen == false && !keptUnread.contains($0.id) && !seenInFlight.contains($0.id) }.map(\.id)
        guard !unseen.isEmpty else {
            didMarkSeen = true
            return
        }
        didMarkSeen = true
        autoSeen = Task { [weak self] in
            let done: Bool
            do {
                let body = try APIClient.encoder.encode(UniboxSeenRequest(emailIDs: unseen, seen: true))
                let _: WorkspaceValue = try await scope.run { try await api.request(.patch, "unibox/seen", bodyData: body) }
                done = true
            } catch let APIError.server(status, _) where (400..<500).contains(status) && status != 408 && status != 429 && status != 499 {
                // Refused for good (access, a moved message): not retried on every refresh.
                done = false
            } catch {
                // Not reached or not answered (408, 499, offline): it may have landed, so counts are reconciled and the next load tries again.
                guard let self, scope == self.boundScope else { return }
                self.autoSeen = nil
                self.didMarkSeen = false
                self.seenRevision += 1
                return
            }
            guard let self, scope == self.boundScope else { return }
            self.autoSeen = nil
            guard done else { return }
            withAnimation(.snappy) {
                for index in self.messages.indices where unseen.contains(self.messages[index].id)
                    && !self.keptUnread.contains(self.messages[index].id) && !self.seenInFlight.contains(self.messages[index].id) {
                    self.messages[index].seen = true
                }
            }
            self.seenRevision += 1
        }
    }

    /// Per-message read/unread; the dot changes only after the server agrees, and failures are thrown for the screen to show.
    func setSeen(_ api: APIClient, messageID: String, seen: Bool) async throws {
        let scope = try actingScope()
        guard !seenInFlight.contains(messageID) else { return }
        seenInFlight.insert(messageID)
        defer { if scope == boundScope { seenInFlight.remove(messageID) } }
        // The open-marks-read request goes first, so it cannot land after this and undo it.
        await autoSeen?.value
        guard scope == boundScope else { throw RequestScopeError.workspaceChanged }
        let body = try APIClient.encoder.encode(UniboxSeenRequest(emailIDs: [messageID], seen: seen))
        // Decoded loosely: the server echoes the body, and its shape is not the point.
        let _: WorkspaceValue = try await scope.run { try await api.request(.patch, "unibox/seen", bodyData: body) }
        guard scope == boundScope else { return }
        if seen { keptUnread.remove(messageID) } else { keptUnread.insert(messageID) }
        withAnimation(.snappy) {
            if let index = messages.firstIndex(where: { $0.id == messageID }) { messages[index].seen = seen }
        }
        seenRevision += 1
    }

    /// Cancels a scheduled send. 404 means it already went out or was cancelled, and says so.
    func cancelScheduled(_ api: APIClient, taskID: String) async throws {
        let scope = try actingScope()
        do {
            let _: EmptyBody = try await scope.run { try await api.delete("unibox/scheduled/\(taskID)") }
        } catch let APIError.server(status, _) where status == 404 {
            if scope == boundScope { withAnimation(.snappy) { scheduled.removeAll { $0.taskID == taskID } } }
            throw UniboxScheduledGone()
        }
        guard scope == boundScope else { return }
        withAnimation(.snappy) { scheduled.removeAll { $0.taskID == taskID } }
    }

    /// Files the whole conversation (`PATCH /v1/unibox/folder`, by thread).
    func file(_ api: APIClient, folder: UniboxFilingFolder) async throws {
        let scope = try actingScope()
        let body = try APIClient.encoder.encode(UniboxMoveFolderRequest(threadIDs: [thread.key], folder: folder.rawValue))
        let _: WorkspaceValue = try await scope.run { try await api.request(.patch, "unibox/folder", bodyData: body) }
    }

    // MARK: Labels + snooze

    /// Labels the picker just read or saved; a read still on its way is superseded so it can't put older ones back.
    func confirmLabels(_ confirmed: [UniboxLabel], scope: UniboxActionScope) {
        guard scope == boundScope else { return }
        _ = begin("labels")
        withAnimation(.snappy) { labels = confirmed }
    }

    func snooze(_ api: APIClient, until: Date) async throws {
        let scope = try actingScope()
        let seq = begin("snooze")
        let snooze: UniboxSnooze = try await scope.run {
            try await api.post("unibox/snooze", body: UniboxSnoozeRequest(threadID: thread.key, snoozedUntil: until), idempotent: false)
        }
        guard isLatest("snooze", seq, scope) else { return }
        snoozedUntil = snooze.snoozedUntil ?? until
    }

    /// Wakes the caller's snooze of this conversation now (`DELETE /unibox/snooze`, which is idempotent).
    func unsnooze(_ api: APIClient) async throws {
        let scope = try actingScope()
        let seq = begin("snooze")
        let _: WorkspaceValue = try await scope.run {
            try await api.delete("unibox/snooze", query: ["thread_id": thread.key])
        }
        guard isLatest("snooze", seq, scope) else { return }
        withAnimation(.snappy) { snoozedUntil = nil }
    }
}

// MARK: - Scheduled sends store

@MainActor
@Observable
final class UniboxScheduledStore {
    private(set) var items: [ScheduledSend] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false

    private var generation = 0

    func load(_ api: APIClient) async {
        generation += 1
        let gen = generation
        isLoading = true
        if !hasLoaded { errorMessage = nil }
        do {
            let envelope: UniboxDataEnvelope<ScheduledSend> = try await api.get("unibox/scheduled")
            guard gen == generation else { return }
            withAnimation(.snappy) { items = envelope.data ?? [] }
            errorMessage = nil
            hasLoaded = true
            isLoading = false
        } catch {
            guard gen == generation else { return }
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    func cancel(_ api: APIClient, taskID: String) async throws {
        do {
            let _: EmptyBody = try await api.delete("unibox/scheduled/\(taskID)")
        } catch let error as APIError {
            // A repeat cancel (or one already fired) 404s; treat as gone.
            if case let .server(status, _) = error, status == 404 {
                withAnimation(.snappy) { items.removeAll { $0.taskID == taskID } }
                return
            }
            throw error
        }
        withAnimation(.snappy) { items.removeAll { $0.taskID == taskID } }
    }
}

// MARK: - Composer store

@MainActor
@Observable
final class UniboxComposerStore {
    private(set) var isSending = false
    private(set) var errorMessage: String?
    /// A send or approval went out from this sheet; nothing more is sent from it.
    private(set) var settled = false
    /// The same request sent again reuses its key, so a lost answer never becomes a second reply.
    private(set) var attempt = SendAttempt()

    /// The dashboard's plain composer cap, in UTF-16 units.
    static let bodyLimit = ComposerBody.plainLimit

    func send(_ api: APIClient, request: UniboxReplyRequest) async throws -> UniboxSendResponse {
        try await post(api, "unibox/reply", body: SendAttempt.encode(request))
    }

    /// Sends the agent draft with the exact reviewed `body`; the server's claim stops a second send, and `expectedSubject` guards the subject.
    func approve(_ api: APIClient, draftID: String, body: String?, expectedSubject: String?) async throws -> UniboxSendResponse {
        try await approve(api, draftID: draftID, request: AgentDraftApproveBody(body: body, expectedSubject: expectedSubject))
    }

    func approve(_ api: APIClient, draftID: String, request: AgentDraftApproveBody) async throws -> UniboxSendResponse {
        try await post(api, Self.approvePath(draftID), body: SendAttempt.encode(request))
    }

    private static func approvePath(_ draftID: String) -> String { "unibox/agent-drafts/\(draftID)/approve" }

    /// Sending `request` now would be a new reply while an earlier attempt may have gone out.
    func needsConfirmation(_ request: UniboxReplyRequest) -> Bool {
        guard let body = try? SendAttempt.encode(request) else { return false }
        return attempt.needsConfirmation("unibox/reply", body: body)
    }

    /// Approving `body` now would be a new request while an earlier approval may have gone out.
    func needsConfirmation(draftID: String, body: String?, expectedSubject: String?) -> Bool {
        needsConfirmation(draftID: draftID, request: AgentDraftApproveBody(body: body, expectedSubject: expectedSubject))
    }

    func needsConfirmation(draftID: String, request: AgentDraftApproveBody) -> Bool {
        guard let data = try? SendAttempt.encode(request) else { return false }
        return attempt.needsConfirmation(Self.approvePath(draftID), body: data)
    }

    /// Claims the agent draft before replying another way so it can't also send; throws `alreadyHandled` if settled first.
    func settleAgentDraft(_ api: APIClient, draftID: String) async throws {
        guard !isSending, !settled else { throw UniboxSendError.alreadySending }
        isSending = true
        defer { isSending = false }
        do {
            let _: WorkspaceValue = try await api.request(.post, "unibox/agent-drafts/\(draftID)/discard")
        } catch let APIError.server(status, _) where status == 404 || status == 409 {
            throw UniboxSendError.alreadyHandled
        }
    }

    /// Sends exactly `body`, the bytes the attempt keys on, so a retry is the same request to the server.
    private func post(_ api: APIClient, _ path: String, body: Data) async throws -> UniboxSendResponse {
        guard !isSending, !settled else { throw UniboxSendError.alreadySending }
        let prepared: SendAttempt.Prepared
        do {
            prepared = try attempt.prepare(path, body: body)
        } catch {
            throw UniboxSendError.failed(error.localizedDescription)
        }
        isSending = true
        errorMessage = nil
        defer { isSending = false }
        let response: UniboxSendResponse
        do {
            response = try await api.request(.post, prepared.path, bodyData: prepared.body, idempotencyKey: prepared.key)
        } catch APIError.decoding {
            // Accepted (2xx) in a shape this build can't read: it went out.
            response = UniboxSendResponse()
        } catch {
            // The approve claim's own refusals (draft changed, or already sent or dismissed), never an idempotency 409.
            let approving = path.hasPrefix("unibox/agent-drafts/")
            let changed = approving && Self.draftChanged(error)
            let handled = approving && !changed && Self.alreadyHandled(error)
            let failure = attempt.failed(error)
            if changed, failure.outcome == .notSent { throw UniboxSendError.draftChanged }
            if handled, failure.outcome == .notSent { throw UniboxSendError.alreadyHandled }
            // A definite refusal because the reseller paused the workspace: nothing went out, and the caller says so.
            if failure.outcome == .notSent, !attempt.mayHaveSent, let code = Self.partnerPause(error) {
                throw UniboxSendError.partnerPaused(code: code, message: failure.message)
            }
            throw UniboxSendError.failed(failure.message)
        }
        attempt.succeeded()
        settled = true
        return response
    }

    /// `organization_suspended` or `organization_cancelled` from `PartnerReadOnlyGate`, which refuses before any work.
    private static func partnerPause(_ error: Error) -> String? {
        guard let code = (error as? APIError)?.code,
              code == "organization_suspended" || code == "organization_cancelled" else { return nil }
        return code
    }

    /// `draft_changed`: the pending draft no longer carries the reviewed subject, so the claim sent nothing.
    private static func draftChanged(_ error: Error) -> Bool {
        guard case let APIError.server(status, payload) = error else { return false }
        return status == 409 && payload?.code == "draft_changed"
    }

    /// `unclaimedDraftError`: the draft is no longer pending, so the claim sent nothing.
    private static func alreadyHandled(_ error: Error) -> Bool {
        guard case let APIError.server(status, _) = error else { return false }
        if status == 404 { return true }
        return status == 409 && SendAttempt.classify(error) == .notSent
    }

    /// The member confirmed sending again although the last attempt may have gone out.
    func sendAgainAnyway() {
        attempt.startOver()
        errorMessage = nil
    }

    /// Best effort: a draft someone already handled is fine to leave.
    func discard(_ api: APIClient, draftID: String) async {
        let _: EmptyBody? = try? await api.post("unibox/agent-drafts/\(draftID)/discard")
    }

    func setError(_ message: String) { errorMessage = message }
    func clearError() { errorMessage = nil }
}

enum UniboxSendError: LocalizedError {
    case alreadySending
    case alreadyHandled
    /// The draft moved on from the version the member reviewed; the claim sent nothing.
    case draftChanged
    /// The workspace's reseller paused it and the server refused before sending; `code` is its refusal code.
    case partnerPaused(code: String, message: String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .alreadySending: "This reply is already being sent."
        case .alreadyHandled: "The inbox agent's draft was already sent or dismissed, so nothing was sent. Close to see the thread as it is now."
        case .draftChanged: "The inbox agent's draft changed since you reviewed it, so nothing was sent. Review the new version before sending."
        case let .partnerPaused(_, message): message
        case let .failed(message): message
        }
    }
}

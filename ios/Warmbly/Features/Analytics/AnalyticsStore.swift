import SwiftUI

/// Loads each section independently; a section never shows another question's answer, and a newer read cancels the older one.
@MainActor
@Observable
final class AnalyticsStore {
    enum Section: Hashable, CaseIterable { case dashboard, deliverability, warmup, accounts }

    var period: AnalyticsPeriod = .week
    /// Narrows the overview's campaign sections; mailbox health stays workspace-wide.
    var campaignFilter = AnalyticsCampaignFilter()

    private(set) var dashboardSlot = AnalyticsSlot<DashboardAnalytics>()
    /// The period before this one, from the next longer range; nil for 90 days or when that read failed.
    private(set) var previous: AnalyticsTotals?
    private(set) var deliverabilitySlot = AnalyticsSlot<DeliverabilitySummary>()
    private(set) var warmupSlot = AnalyticsSlot<WarmupAnalytics>()
    private(set) var accountsSlot = AnalyticsSlot<[AccountHealthRow]>()
    /// How much of the mailbox health list was read.
    private(set) var accountsExtent: AnalyticsListExtent = .complete
    private(set) var loadingMoreAccounts = false
    private(set) var moreAccountsFailure: AnalyticsFailure?

    /// The context the shown answers belong to; a change drops all of them.
    private(set) var context: String?
    private var tickets: [Section: Int] = [:]
    private var tasks: [Section: Task<Void, Never>] = [:]
    private var accountIndex: [String: Int] = [:]
    private var brands: [String: (brand: MailboxBrand?, avatar: String?)] = [:]

    /// Health is read 1000 rows a page; past this many pages the rest loads on request.
    private static let accountPagesPerLoad = 5

    // MARK: Read-outs kept for the views

    var dashboard: DashboardAnalytics? { dashboardSlot.value }
    var deliverability: DeliverabilitySummary? { deliverabilitySlot.value }
    var warmup: WarmupAnalytics? { warmupSlot.value }
    var accounts: [AccountHealthRow] { accountsSlot.value ?? [] }
    var dashboardError: String? { dashboardSlot.failure?.message }
    var deliverabilityError: String? { deliverabilitySlot.failure?.message }
    var warmupError: String? { warmupSlot.failure?.message }
    var accountsError: String? { accountsSlot.failure?.message }
    var isLoading: Bool { dashboardSlot.loading || deliverabilitySlot.loading || warmupSlot.loading || accountsSlot.loading }

    /// Accounts actively warming, for the drawer's live badge.
    var warmingCount: Int {
        accounts.count { $0.warmupStatus?.enabled == true && $0.warmupStatus?.paused != true }
    }

    /// Accounts whose health checks flagged problems.
    var issueCount: Int {
        accounts.count { $0.health?.status == "warning" || $0.health?.status == "error" }
    }

    // MARK: Loading

    /// Loads every section the member's access reaches. Workspace-wide sections are never asked for by a restricted member.
    func load(_ api: APIClient, access: AnalyticsAccess) async {
        guard adopt(access) else { return }
        var started: [Task<Void, Never>] = [start(.dashboard, api, access), start(.accounts, api, access)]
        if access.readsWorkspace {
            started += [start(.deliverability, api, access), start(.warmup, api, access)]
        }
        for task in started { await task.value }
    }

    /// Reads one section again, as its retry button does.
    func reload(_ section: Section, _ api: APIClient, access: AnalyticsAccess) async {
        guard adopt(access) else { return }
        if section == .deliverability || section == .warmup, !access.readsWorkspace { return }
        await start(section, api, access).value
    }

    /// Reloads only the overview, for a filter or period change.
    func reloadDashboard(_ api: APIClient, access: AnalyticsAccess) async {
        await reload(.dashboard, api, access: access)
    }

    /// Forgets every answer and stops every read, for a workspace, role or sign-in change.
    func reset() {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        for section in Section.allCases { tickets[section, default: 0] += 1 }
        campaignFilter = AnalyticsCampaignFilter()
        dashboardSlot.clear()
        previous = nil
        deliverabilitySlot.clear()
        warmupSlot.clear()
        accountsSlot.clear()
        accountsExtent = .complete
        loadingMoreAccounts = false
        moreAccountsFailure = nil
        accountIndex = [:]
        brands = [:]
        seenCursors = []
        context = nil
    }

    /// Takes on `access` as the context; another context first drops everything shown.
    private func adopt(_ access: AnalyticsAccess) -> Bool {
        if context != access.context {
            reset()
            context = access.context
        }
        return access.canView
    }

    @discardableResult
    private func start(_ section: Section, _ api: APIClient, _ access: AnalyticsAccess) -> Task<Void, Never> {
        tasks[section]?.cancel()
        tickets[section, default: 0] += 1
        let ticket = tickets[section, default: 0]
        let task = Task { [weak self] in
            guard let self else { return }
            switch section {
            case .dashboard: await self.loadDashboard(api, ticket: ticket)
            case .deliverability: await self.loadDeliverability(api, ticket: ticket)
            case .warmup: await self.loadWarmup(api, ticket: ticket)
            case .accounts: await self.loadAccounts(api, listMailboxes: access.canViewCampaigns, ticket: ticket)
            }
        }
        tasks[section] = task
        return task
    }

    /// Whether `ticket` is still the newest read of `section` in this context.
    private func current(_ section: Section, _ ticket: Int, _ context: String?) -> Bool {
        tickets[section] == ticket && self.context == context && !Task.isCancelled
    }

    private var contextKey: String { context ?? "" }

    // MARK: Dashboard

    /// The key of a dashboard read for this context, period and filter; share cards check against the same one.
    nonisolated static func dashboardKey(context: String?, period: AnalyticsPeriod, filter: AnalyticsCampaignFilter) -> String {
        (context ?? "") + "|\(period.rawValue)|" + filter.campaigns.sorted().joined(separator: ",") + "|" + filter.folders.sorted().joined(separator: ",")
    }

    private var dashboardQuery: [String: String?] {
        var query: [String: String?] = ["period": period.rawValue]
        if !campaignFilter.campaigns.isEmpty { query["campaign_ids"] = campaignFilter.campaigns.sorted().joined(separator: ",") }
        if !campaignFilter.folders.isEmpty { query["folder_ids"] = campaignFilter.folders.sorted().joined(separator: ",") }
        return query
    }

    private func loadDashboard(_ api: APIClient, ticket: Int) async {
        let context = self.context
        let query = dashboardQuery
        let wanted = period
        let key = Self.dashboardKey(context: context, period: wanted, filter: campaignFilter)
        if dashboardSlot.key != key { previous = nil }
        dashboardSlot.begin(key)
        async let comparison: DashboardAnalytics? = Self.comparison(api, query: query, period: wanted)
        do {
            let result: DashboardAnalytics = try await api.get("analytics/dashboard", query: query)
            let longer = await comparison
            guard current(.dashboard, ticket, context) else { return }
            dashboardSlot.succeed(key, result)
            previous = longer.map { AnalyticsTotals.before(days: wanted.days, in: $0.dailyTrend ?? []) }
        } catch {
            guard current(.dashboard, ticket, context) else { return }
            guard let failure = AnalyticsFailure(error) else { dashboardSlot.cancel(); return }
            dashboardSlot.fail(key, failure)
            if dashboardSlot.value == nil { previous = nil }
        }
    }

    /// The next longer range, whose older days are this period's predecessor; nil when it can't be read.
    private static func comparison(_ api: APIClient, query: [String: String?], period: AnalyticsPeriod) async -> DashboardAnalytics? {
        let longer: AnalyticsPeriod? = switch period {
        case .week: .month
        case .month: .quarter
        case .quarter: nil
        }
        guard let longer else { return nil }
        var query = query
        query["period"] = longer.rawValue
        return try? await api.get("analytics/dashboard", query: query)
    }

    /// Campaigns and folders in the filter the server no longer recognises in this workspace.
    var unrecognisedFilter: AnalyticsCampaignFilter {
        guard let scope = dashboard?.scope, dashboardSlot.key != nil else { return AnalyticsCampaignFilter() }
        return AnalyticsCampaignFilter(
            campaigns: campaignFilter.campaigns.subtracting((scope.campaigns ?? []).map(\.id)),
            folders: campaignFilter.folders.subtracting((scope.folders ?? []).map(\.id))
        )
    }

    /// Removes only the picks the server no longer recognises; never widens a narrowed view to the whole workspace on its own.
    func dropUnrecognisedFilter() {
        let gone = unrecognisedFilter
        campaignFilter = AnalyticsCampaignFilter(
            campaigns: campaignFilter.campaigns.subtracting(gone.campaigns),
            folders: campaignFilter.folders.subtracting(gone.folders)
        )
    }

    /// "All campaigns", a folder or campaign name, or a count.
    func scopeLabel(folderName: (String) -> String?) -> String {
        let filter = campaignFilter
        if filter.isEmpty { return "All campaigns" }
        let scope = dashboard?.scope
        let count = scope?.campaignCount
        let total = count.map { " · \($0) campaign\($0 == 1 ? "" : "s")" } ?? ""
        if filter.campaigns.isEmpty, filter.folders.count == 1, let id = filter.folders.first {
            let name = scope?.folders?.first { $0.id == id }?.name ?? folderName(id)
            return (name ?? "1 folder") + total
        }
        if filter.folders.isEmpty, filter.campaigns.count == 1, let id = filter.campaigns.first {
            return scope?.campaigns?.first { $0.id == id }?.name ?? "1 campaign"
        }
        if filter.folders.isEmpty {
            let n = count ?? filter.campaigns.count
            return "\(n) campaign\(n == 1 ? "" : "s")"
        }
        var parts = ["\(filter.folders.count) folder\(filter.folders.count == 1 ? "" : "s")"]
        if !filter.campaigns.isEmpty {
            parts.append("\(filter.campaigns.count) campaign\(filter.campaigns.count == 1 ? "" : "s")")
        }
        return parts.joined(separator: " + ") + total
    }

    // MARK: Deliverability

    private func loadDeliverability(_ api: APIClient, ticket: Int) async {
        let context = self.context
        let days = period.days
        let key = contextKey + "|\(days)"
        let to = Date()
        let from = to.addingTimeInterval(-Double(days) * 86400)
        deliverabilitySlot.begin(key)
        let iso = ISO8601DateFormatter()
        do {
            let result: DeliverabilitySummary = try await api.get(
                "analytics/deliverability",
                query: ["from": iso.string(from: from), "to": iso.string(from: to)]
            )
            guard current(.deliverability, ticket, context) else { return }
            deliverabilitySlot.succeed(key, result)
        } catch {
            guard current(.deliverability, ticket, context) else { return }
            guard let failure = AnalyticsFailure(error) else { deliverabilitySlot.cancel(); return }
            deliverabilitySlot.fail(key, failure)
        }
    }

    // MARK: Warmup

    private func loadWarmup(_ api: APIClient, ticket: Int) async {
        let context = self.context
        // from/to are required whole UTC days; no email_id = all accounts.
        let window = AnalyticsWindow.utcDays(period.days)
        let key = contextKey + "|\(window.from)|\(window.to)"
        warmupSlot.begin(key)
        do {
            let result: WarmupAnalytics = try await api.get("analytics/warmup", query: ["from": window.from, "to": window.to])
            guard current(.warmup, ticket, context) else { return }
            warmupSlot.succeed(key, result)
        } catch {
            guard current(.warmup, ticket, context) else { return }
            guard let failure = AnalyticsFailure(error) else { warmupSlot.cancel(); return }
            warmupSlot.fail(key, failure)
        }
    }

    // MARK: Mailbox health

    /// A mailbox's health row by id.
    func account(id: String) -> AccountHealthRow? {
        accountIndex[id].flatMap { accounts.indices.contains($0) ? accounts[$0] : nil }
    }

    /// A mailbox's avatar by id, branded once the health rows have loaded.
    func mailboxAvatar(id: String, email: String?, size: CGFloat) -> MailboxAvatar {
        let row = account(id: id)
        return MailboxAvatar(
            email: email ?? row?.email ?? "",
            avatarURL: row?.avatarURL,
            brand: row?.resolvedBrand ?? MailboxBrand(provider: nil, mailHost: nil),
            seed: id,
            size: size
        )
    }

    private struct AccountsPage {
        var rows: [AccountHealthRow]
        var extent: AnalyticsListExtent
    }

    /// Pages of health from `cursor`, stopping at the page budget, the end, or a cursor that leads nowhere.
    private static func accountPages(_ api: APIClient, from cursor: String?, seen: inout Set<String>) async throws -> AccountsPage {
        var rows: [AccountHealthRow] = []
        var cursor = cursor
        for _ in 0 ..< accountPagesPerLoad {
            var query: [String: String?] = ["limit": "1000"]
            if let cursor { query["cursor"] = cursor }
            let page: AnalyticsDataEnvelope<AccountHealthRow> = try await api.get("analytics/accounts", query: query)
            try Task.checkCancellation()
            let fresh = page.data ?? []
            rows += fresh
            guard page.pagination?.hasMore == true else { return AccountsPage(rows: rows, extent: .complete) }
            guard let next = page.pagination?.nextCursor, !next.isEmpty else {
                return AccountsPage(rows: rows, extent: .broken("The server said more mailboxes exist but gave no way to read them."))
            }
            guard seen.insert(next).inserted else {
                return AccountsPage(rows: rows, extent: .broken("The server repeated a page, so the rest of the list couldn't be read."))
            }
            if fresh.isEmpty {
                return AccountsPage(rows: rows, extent: .broken("The server returned an empty page before the end of the list."))
            }
            cursor = next
        }
        return AccountsPage(rows: rows, extent: cursor.map { .more(cursor: $0) } ?? .complete)
    }

    private var seenCursors: Set<String> = []

    private func loadAccounts(_ api: APIClient, listMailboxes: Bool, ticket: Int) async {
        let context = self.context
        let key = contextKey
        accountsSlot.begin(key)
        moreAccountsFailure = nil
        loadingMoreAccounts = false
        do {
            async let list = Self.mailboxBrands(api, enabled: listMailboxes)
            var seen: Set<String> = []
            let page = try await Self.accountPages(api, from: nil, seen: &seen)
            let joined = await list
            guard current(.accounts, ticket, context) else { return }
            brands = joined
            seenCursors = seen
            accountsExtent = page.extent
            setAccounts(page.rows, key: key)
        } catch {
            guard current(.accounts, ticket, context) else { return }
            guard let failure = AnalyticsFailure(error) else { accountsSlot.cancel(); return }
            accountsSlot.fail(key, failure)
            if accountsSlot.value == nil {
                accountIndex = [:]
                accountsExtent = .complete
            }
        }
    }

    /// Reads the next pages of mailbox health after a partial first read.
    func loadMoreAccounts(_ api: APIClient, access: AnalyticsAccess) async {
        guard context == access.context, access.canView, case let .more(cursor) = accountsExtent,
              !loadingMoreAccounts, !accountsSlot.loading, let key = accountsSlot.key else { return }
        let context = self.context
        let ticket = tickets[.accounts, default: 0]
        loadingMoreAccounts = true
        moreAccountsFailure = nil
        var seen = seenCursors
        do {
            let page = try await Self.accountPages(api, from: cursor, seen: &seen)
            guard current(.accounts, ticket, context), accountsSlot.key == key else { return }
            seenCursors = seen
            var known = Set(accounts.map(\.id))
            let fresh = page.rows.filter { known.insert($0.id).inserted }
            accountsExtent = page.extent
            loadingMoreAccounts = false
            setAccounts(accounts + fresh, key: key)
        } catch {
            guard current(.accounts, ticket, context) else { return }
            loadingMoreAccounts = false
            moreAccountsFailure = AnalyticsFailure(error)
        }
    }

    private func setAccounts(_ rows: [AccountHealthRow], key: String) {
        let all = rows.map { row in
            var row = row
            if let match = brands[row.id] {
                row.brand = match.brand
                row.avatarURL = match.avatar
            }
            return row
        }
        accountsSlot.succeed(key, all)
        accountIndex = Dictionary(all.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }

    /// Brand and avatar from the mailbox list, a cosmetic join: a mailbox missing from it falls back to its provider's brand.
    private static func mailboxBrands(_ api: APIClient, enabled: Bool) async -> [String: (brand: MailboxBrand?, avatar: String?)] {
        guard enabled else { return [:] }
        var out: [String: (brand: MailboxBrand?, avatar: String?)] = [:]
        var cursor: String?
        var seen: Set<String> = []
        for _ in 0 ..< 10 {
            var query: [String: String?] = ["limit": "200"]
            if let cursor { query["cursor"] = cursor }
            guard let page: ListResponse<EmailAccount> = try? await api.get("emails", query: query) else { break }
            for mailbox in page.data where out[mailbox.id] == nil { out[mailbox.id] = (mailbox.brand, mailbox.avatarURL) }
            guard page.pagination?.hasMore == true, let next = page.pagination?.nextCursor, !next.isEmpty,
                  seen.insert(next).inserted, !page.data.isEmpty else { break }
            cursor = next
        }
        return out
    }
}

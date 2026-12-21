import Foundation
import SwiftUI

/// Where the detail's sync status read stands.
enum MailboxSyncLoad: Equatable {
    case idle, loading
    /// The last read answered with a status.
    case loaded
    /// The last read answered 2xx with nothing in it.
    case empty
    /// The member's role can't read it.
    case denied
    case failed(String)
}

/// What a warmup lifecycle confirmation described; Cloud-warmed mailboxes are judged by Cloud's own report.
struct MailboxWarmupLifecycleReview: Equatable {
    var owner: MailboxWarmupOwner
    var local: MailboxWarmupState?
    var cloud: CloudWarmupActivity?
}

/// What the member may read on the detail, resolved from the session when it opens.
struct MailboxDetailAccess: Equatable {
    /// The row and every side read take View campaigns.
    var view = true
    /// `/analytics/accounts/:id` takes View analytics.
    var analytics = false
    /// Warmup history and placement read workspace analytics, which restricted access never includes.
    var history = false
    /// Filter tag reads and every write take Manage mailboxes.
    var manage = false
    /// The member may read this server's Warmbly Cloud link (Manage mailboxes, not on a hosted server).
    var cloud = false
    /// Whether the server said it is self-hosted; nil when it didn't answer.
    var selfHosted: Bool?
}

/// Detail-screen store: keeps the mailbox row fresh (`GET /emails/:id`), pulls
/// the per-account health snapshot (`/analytics/accounts/:id`), and the side
/// resources the drawer reads beside the row: sync, certificates, sending
/// identity, sending behaviour and today's plan, tracking domain, filter tag,
/// warmup ban status, partner enablement, warmup history and the Warmbly Cloud
/// enrollment. Every read is bound to the member and workspace it opened in and
/// is skipped without the permission its route takes.
///
/// Edits are optimistic and serialized: each local change stays on screen until
/// its own PATCH answers, later edits are replayed over every server row that
/// arrives, and a failure rolls back only the edit that failed.
@MainActor
@Observable
final class MailboxDetailStore {
    private(set) var account: EmailAccount
    private(set) var analytics: AccountAnalytics?
    /// Where the last `GET /analytics/accounts/:id` stands; a failed or mismatched answer clears `analytics`.
    private(set) var analyticsLoad = MailboxSyncLoad.idle
    private(set) var authCheck: AuthCheckResult?
    private(set) var banStatus: MailboxBanStatus?
    private(set) var sync: MailboxSyncStatus?
    /// Where the last `GET /emails/:id/sync` stands; `sync` keeps the previous answer through a failed refresh.
    private(set) var syncLoad = MailboxSyncLoad.idle
    /// When `sync` arrived, so a kept answer says how old it is.
    private(set) var syncReadAt: Date?
    private(set) var certificates: MailboxCertificates?
    private(set) var identity: MailboxSendIdentity?
    private(set) var behavior: MailboxSendingBehavior?
    /// False when this instance has no sending behaviour service; the section hides.
    private(set) var behaviorAvailable = true
    private(set) var plan: MailboxDailyPlan?
    private(set) var tracking: MailboxTrackingDomain?
    private(set) var filterTag: MailboxFilterTag?
    private(set) var partner: MailboxPartnerRow?
    private(set) var history: MailboxWarmupHistory?
    private(set) var historyIssue: String?
    private(set) var historyDays = 30
    /// Whether Warmbly Cloud handles this mailbox, from the last read of the link.
    private(set) var cloudOwnership = MailboxCloudOwnership.hidden
    /// The last answered link read, for reachability and how old the report is.
    private(set) var cloudLink: MailboxCloudLink?
    private(set) var isCheckingAuth = false
    private(set) var isSaving = false
    /// The mailbox is gone (deleted elsewhere or outside this workspace).
    private(set) var isGone = false
    /// True once a full row arrived (GET or PATCH), so views stop preferring analytics for fields a list row omits.
    private(set) var rowEdited = false
    /// The last read of the row failed for a reason other than a missing mailbox.
    private(set) var rowIssue: String?
    var actionError: String?

    private(set) var access = MailboxDetailAccess()
    /// The member and workspace this detail opened in; every request carries it.
    private(set) var owner: WorkspaceOwner?

    // The server's latest row and the local edits not yet confirmed, in the order they were made.
    @ObservationIgnored private var confirmed: EmailAccount
    @ObservationIgnored private var edits: [(id: Int, mutate: (inout EmailAccount) -> Void)] = []
    @ObservationIgnored private var nextEditID = 0
    /// Bumped whenever a write answers, so a read that started earlier does not replace it.
    @ObservationIgnored private var writeEpoch = 0
    /// PATCHes go out one at a time, in order, so an older answer never lands after a newer one.
    @ObservationIgnored private var writeTail: Task<Void, Never>?
    // A stepper burst: every tap shows at once and the burst goes out as one PATCH after a pause.
    @ObservationIgnored private var burstEdits: [Int] = []
    @ObservationIgnored private var burstBody = MailboxUpdateBody()
    @ObservationIgnored private var burstTask: Task<Void, Never>?
    @ObservationIgnored private var historyGeneration = 0
    /// Bumped by every sync read and by a member, permission or interest change, so a late answer is dropped.
    @ObservationIgnored private var syncGeneration = 0
    /// Bumped by every row read, so an earlier read never lands over a later one.
    @ObservationIgnored private var rowGeneration = 0
    /// Bumped by every Cloud link read and by a member or access change, so a late read never settles ownership.
    @ObservationIgnored private var cloudGeneration = 0
    /// Bumped by every health read and by a member, sign-in or access change, so a late answer is dropped.
    @ObservationIgnored private var analyticsGeneration = 0
    /// Bumped by every ban status read and by a member change, so another workspace's notice never lands here.
    @ObservationIgnored private var banGeneration = 0
    /// The mailbox this detail opened for; no server row for another id or workspace replaces it.
    @ObservationIgnored private let mailboxID: String

    init(account: EmailAccount) {
        self.account = account
        self.confirmed = account
        self.mailboxID = account.id
    }

    /// This mailbox in the workspace the detail is bound to.
    private var mailboxIdentity: MailboxIdentity? { MailboxIdentity(id: mailboxID, owner: owner) }

    /// A server row is this mailbox, for this member's workspace.
    private func accepts(_ row: EmailAccount) -> Bool { mailboxIdentity?.confirms(row) == true }

    // Matches the web's presence resource key so iOS and web viewers merge.
    var presenceKey: String { "mailbox:\(account.id)" }

    /// The mailbox's row in this server's Warmbly Cloud link, enrolled or not.
    var cloudRow: WorkspaceDocument? { cloudOwnership.row }

    /// Warmbly Cloud keeps this mailbox's warmup settings and lifecycle, as the server routes them.
    var isCloudManaged: Bool { cloudOwnership.ownsWarmupSettings }

    /// Who decides warmup here, shown as the list and web show it; unknown while the link is being read or couldn't be.
    var warmupOwner: MailboxWarmupOwner {
        switch cloudOwnership {
        case .notApplicable, .local: .local
        case .cloud(let row): isCloudManaged && !CloudWarmupActivity(row).settling ? .cloud : .settling
        case .hidden: access.selfHosted == false ? .local : .unknown
        case .checking, .unknown: .unknown
        }
    }

    /// Why an enrolled mailbox's warmup waits, in Cloud's words when it gave any.
    var settlingReason: String? {
        guard warmupOwner == .settling, case .cloud(let row) = cloudOwnership else { return nil }
        let base = switch CloudWarmupActivity(row) {
        case .removing: "Its removal from Warmbly Cloud is still finishing."
        case .connecting: "Its enrollment in Warmbly Cloud is still finishing."
        case .needsCredential: "Warmbly Cloud is waiting for this mailbox's credential."
        default: "Warmbly Cloud hasn't reported this mailbox's settings yet."
        }
        let cloudSays = row.object("cloud").rows("errors").first?.text("message") ?? ""
        let note = cloudSays.isEmpty ? "" : " Warmbly Cloud reports \"\(cloudSays)\"."
        return "\(base)\(note) Warmup changes wait until it settles. Check again in a moment."
    }

    /// A live purchase or a partner-attached mailbox is cancelled or reconnected elsewhere, never removed here.
    var isRemovalLocked: Bool { account.isLivePurchase || partner?.managed == true }

    var removalLockReason: String? {
        if account.isLivePurchase {
            return "Bought through Warmbly, so it can't be disconnected or reconnected while its store subscription is active, and stays billed until that subscription ends. Switch it off to pause it. The app shows store billing but doesn't change it."
        }
        if partner?.managed == true {
            return "Your partner attached this mailbox, so it is removed or reconnected from their workspace."
        }
        return nil
    }

    /// Binds the detail to who opened it and what they may read. A different owner starts over.
    func bind(owner: WorkspaceOwner?, access: MailboxDetailAccess) {
        if let current = self.owner, current != owner {
            edits.removeAll()
            burstEdits.removeAll()
            burstBody = MailboxUpdateBody()
            burstTask?.cancel()
            burstTask = nil
            resetAnalytics()
            banGeneration += 1
            banStatus = nil
            history = nil
            cloudOwnership = .hidden
            cloudLink = nil
            filterTag = nil
            resetSync()
            rowGeneration += 1
        }
        if !access.view || !access.analytics || access.analytics != self.access.analytics { resetAnalytics() }
        if !access.view {
            banGeneration += 1
            banStatus = nil
        }
        if self.owner != owner || access.cloud != self.access.cloud || access.selfHosted != self.access.selfHosted || !access.view {
            cloudGeneration += 1
        }
        if !access.view || access.manage != self.access.manage { syncGeneration += 1 }
        if !access.view { resetSync() }
        self.owner = owner
        self.access = access
        if !access.history { history = nil }
        if !access.manage { filterTag = nil }
        if !access.cloud {
            cloudOwnership = access.selfHosted == false ? .notApplicable : .hidden
            cloudLink = nil
        }
    }

    /// Adopts a row another write returned (reconnect) under unconfirmed edits; another mailbox's or workspace's row is refused.
    @discardableResult
    func apply(_ updated: EmailAccount) -> Bool {
        guard accepts(updated) else {
            actionError = MailboxRecordCopy.unconfirmedWrite
            return false
        }
        writeEpoch += 1
        confirmed = updated
        rowEdited = true
        recompute()
        return true
    }

    private func recompute(animated: Bool = true) {
        var next = confirmed
        for edit in edits { edit.mutate(&next) }
        if animated {
            withAnimation(.snappy) { account = next }
        } else {
            account = next
        }
    }

    private func addEdit(_ mutate: @escaping (inout EmailAccount) -> Void) -> Int {
        nextEditID += 1
        edits.append((nextEditID, mutate))
        recompute()
        return nextEditID
    }

    /// Ends edits: a server row replaces the base, a failure only drops them.
    private func finish(_ ids: [Int], server: EmailAccount?) {
        let done = Set(ids)
        edits.removeAll { done.contains($0.id) }
        if let server {
            writeEpoch += 1
            confirmed = server
            rowEdited = true
        }
        recompute()
    }

    /// Mutates the confirmed row after a write that answers without one.
    private func adopt(_ change: (inout EmailAccount) -> Void) {
        writeEpoch += 1
        change(&confirmed)
        recompute()
    }

    /// Runs a request for the owner this detail opened for; nothing goes out for another.
    private func bound<T>(_ operation: () async throws -> T) async throws -> T {
        try await bound(as: owner, operation)
    }

    /// Runs a request for the owner a queued write was made for, never whoever holds the screen when it runs.
    private func bound<T>(as asked: WorkspaceOwner?, _ operation: () async throws -> T) async throws -> T {
        guard let asked else { return try await operation() }
        return try await WorkspaceContext.$owner.withValue(asked) { try await operation() }
    }

    /// Runs `work` after every earlier write; `stale` instead when the member, workspace or write access moved meanwhile.
    private func enqueue(_ work: @escaping @MainActor () async -> Void, stale: @escaping @MainActor () -> Void = {}) async {
        let previous = writeTail
        let asked = owner
        let allowed = access.manage
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, asked == self.owner, !allowed || self.access.manage else {
                stale()
                return
            }
            await work()
        }
        writeTail = task
        await task.value
    }

    /// A switch or sign-out cancelled it; nothing to report to this screen.
    private static func isScopeCancel(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let scope = error as? RequestScopeError, scope != .serverChanged { return true }
        return (error as? URLError)?.code == .cancelled
    }

    // MARK: Loading

    /// Everything the first paint needs; each read fails on its own and is skipped without its permission.
    func loadAll(_ api: APIClient, canManage: Bool) async {
        if canManage != access.manage {
            var next = access
            next.manage = canManage
            access = next
        }
        async let row: Void = loadAccount(api)
        async let status: Void = loadAnalytics(api)
        async let ban: Void = loadBanStatus(api)
        async let side: Void = loadSideResources(api, canManage: access.manage)
        async let past: Void = loadHistory(api)
        async let cloud: Void = loadCloud(api)
        _ = await (row, status, ban, side, past, cloud)
    }

    func loadSideResources(_ api: APIClient, canManage: Bool) async {
        guard access.view else { return }
        async let s: Void = loadSync(api)
        async let i: Void = loadIdentity(api)
        async let b: Void = loadBehavior(api)
        async let t: Void = loadTracking(api)
        async let c: Void = loadCertificates(api)
        async let p: Void = loadPartner(api)
        _ = await (s, i, b, t, c, p)
        // The filter tag is read behind manage-emails, like its writes.
        if canManage, access.manage { await loadFilterTag(api) }
    }

    func loadAccount(_ api: APIClient) async {
        guard access.view else { return }
        rowGeneration += 1
        let generation = rowGeneration
        let epoch = writeEpoch
        let id = mailboxID
        let asked = owner
        // A switch, lost access or a newer read makes this answer stale.
        let current = { [weak self] () -> Bool in
            guard let self else { return false }
            return generation == self.rowGeneration && asked == self.owner && self.access.view
        }
        do {
            let row: EmailAccount = try await bound(as: asked) { try await api.get("emails/\(id)") }
            guard current() else { return }
            guard accepts(row) else {
                rowIssue = "The server answered with a different mailbox, so the details shown may be out of date. Refresh to try again."
                return
            }
            rowIssue = nil
            // A write answered while this read was out; its row is newer.
            guard epoch == writeEpoch else { return }
            rowEdited = true
            confirmed = row
            recompute()
        } catch let error as APIError where error.httpStatusForMailbox == 404 {
            guard current() else { return }
            isGone = true
        } catch {
            guard current() else { return }
            if Self.isScopeCancel(error) { return }
            // The row on screen stays; say it may be stale.
            rowIssue = error.localizedDescription
        }
    }

    /// Reads this mailbox's health; only the newest answer for the same member, workspace and sign-in is shown as current.
    func loadAnalytics(_ api: APIClient) async {
        guard access.view, access.analytics else {
            resetAnalytics()
            return
        }
        analyticsGeneration += 1
        let generation = analyticsGeneration
        let id = mailboxID
        let asked = owner
        let identity = await api.identity
        guard generation == analyticsGeneration else { return }
        guard asked == owner, access.view, access.analytics else {
            resetAnalytics()
            return
        }
        analyticsLoad = .loading
        // Nil when a newer read owns the outcome; false when the scope moved and this one clears what it would show.
        let current = { [weak self] () async -> Bool? in
            guard let self, generation == self.analyticsGeneration else { return nil }
            let now = await api.identity
            guard generation == self.analyticsGeneration else { return nil }
            return asked == self.owner && self.access.view && self.access.analytics && now == identity
        }
        do {
            let status: AccountAnalytics = try await WorkspaceContext.$identity.withValue(identity) {
                try await bound(as: asked) { try await api.get("analytics/accounts/\(id)") }
            }
            guard let live = await current() else { return }
            guard live else {
                resetAnalytics()
                return
            }
            guard mailboxIdentity?.matches(id: status.id) == true else {
                analytics = nil
                analyticsLoad = .failed("The server answered with another mailbox's health, so none is shown.")
                return
            }
            withAnimation { analytics = status }
            analyticsLoad = .loaded
        } catch {
            guard let live = await current() else { return }
            guard live else {
                resetAnalytics()
                return
            }
            if Self.isScopeCancel(error) {
                analyticsLoad = analytics == nil ? .idle : .loaded
                return
            }
            analytics = nil
            analyticsLoad = (error as? APIError)?.httpStatusForMailbox == 403 ? .denied : .failed(error.localizedDescription)
        }
    }

    private func resetAnalytics() {
        analyticsGeneration += 1
        analytics = nil
        analyticsLoad = .idle
    }

    /// The warmup block notice; kept through a transient failure, but never from another workspace or mailbox.
    func loadBanStatus(_ api: APIClient) async {
        guard access.view else {
            banGeneration += 1
            banStatus = nil
            return
        }
        banGeneration += 1
        let generation = banGeneration
        let id = mailboxID
        let asked = owner
        do {
            let value: MailboxBanStatus = try await bound(as: asked) { try await api.get("emails/\(id)/warmup/ban-status") }
            guard generation == banGeneration, asked == owner, access.view else { return }
            // Older answers may omit the id; one that names another mailbox is dropped.
            if let named = value.emailAccountID, mailboxIdentity?.matches(id: named) != true {
                banStatus = nil
                return
            }
            banStatus = value
        } catch {
            guard generation == banGeneration, asked == owner else { return }
            if [403, 404].contains((error as? APIError)?.httpStatusForMailbox) { banStatus = nil }
        }
    }

    /// Reads sync status; a failure stays visible with a retry, and answers from a stale scope or older read are dropped.
    func loadSync(_ api: APIClient) async {
        guard access.view else {
            resetSync()
            return
        }
        syncGeneration += 1
        let generation = syncGeneration
        let id = account.id
        let asked = owner
        let identity = await api.identity
        guard generation == syncGeneration else { return }
        syncLoad = .loading
        let still = { [weak self] () async -> Bool in
            guard let self else { return false }
            let now = await api.identity
            return generation == self.syncGeneration && asked == self.owner && id == self.account.id && self.access.view && now == identity
        }
        do {
            let value: MailboxSyncStatus = try await WorkspaceContext.$identity.withValue(identity) {
                try await bound { try await api.get("emails/\(id)/sync") }
            }
            guard await still() else { return }
            sync = value
            syncReadAt = .now
            syncLoad = value.isEmpty ? .empty : .loaded
        } catch {
            guard await still() else { return }
            if Self.isScopeCancel(error) {
                syncLoad = sync == nil ? .idle : .loaded
                return
            }
            if (error as? APIError)?.httpStatusForMailbox == 403 {
                sync = nil
                syncReadAt = nil
                syncLoad = .denied
            } else {
                syncLoad = .failed(error.localizedDescription)
            }
        }
    }

    private func resetSync() {
        syncGeneration += 1
        sync = nil
        syncReadAt = nil
        syncLoad = .idle
    }

    func loadIdentity(_ api: APIClient) async {
        guard access.view else { return }
        let id = account.id
        if let value: MailboxSendIdentity = try? await bound({ try await api.get("emails/\(id)/identity") }) { identity = value }
    }

    func loadCertificates(_ api: APIClient) async {
        guard access.view, account.provider == "smtp_imap", account.authMethod != "delegated" else { return }
        let id = account.id
        if let value: MailboxCertificates = try? await bound({ try await api.get("emails/\(id)/certificates") }) { certificates = value }
    }

    func loadTracking(_ api: APIClient) async {
        guard access.view else { return }
        let id = account.id
        if let value: MailboxTrackingDomain = try? await bound({ try await api.get("emails/\(id)/track") }) { tracking = value }
    }

    func loadFilterTag(_ api: APIClient) async {
        guard access.manage else { return }
        let id = account.id
        if let value: MailboxFilterTag = try? await bound({ try await api.get("emails/\(id)/warmup-filter-tag") }) { filterTag = value }
    }

    func loadPartner(_ api: APIClient) async {
        guard access.view else { return }
        guard let page: ListResponse<MailboxPartnerRow> = try? await bound({ try await api.get("emails/partner") }) else { return }
        partner = page.data.first { $0.emailAccountID == account.id }
    }

    func loadBehavior(_ api: APIClient) async {
        guard access.view else { return }
        let id = account.id
        do {
            let value: MailboxSendingBehavior = try await bound { try await api.get("emails/\(id)/behavior") }
            behavior = value
            behaviorAvailable = true
            plan = try? await bound { try await api.get("emails/\(id)/behavior/plan") }
        } catch let error as APIError where [400, 501, 503].contains(error.httpStatusForMailbox) {
            behaviorAvailable = false
        } catch {
            // Transient; the section shows what it last had.
        }
    }

    /// The mailbox's warmup sends, replies and arrivals over the chosen window, in UTC days.
    func loadHistory(_ api: APIClient, days: Int? = nil) async {
        if let days { historyDays = days }
        guard access.history else {
            history = nil
            return
        }
        historyGeneration += 1
        let generation = historyGeneration
        let span = historyDays
        let today = TrendDay.utc.startOfDay(for: .now)
        let from = TrendDay.utc.date(byAdding: .day, value: -(span - 1), to: today) ?? today
        let query: [String: String?] = [
            "email_id": account.id,
            "from": TrendDay.key.string(from: from),
            "to": TrendDay.key.string(from: today),
        ]
        do {
            let value: MailboxWarmupHistory = try await bound { try await api.get("analytics/warmup", query: query) }
            guard generation == historyGeneration else { return }
            withAnimation { history = value }
            historyIssue = nil
        } catch {
            guard generation == historyGeneration, !Self.isScopeCancel(error) else { return }
            historyIssue = (error as? APIError)?.httpStatusForMailbox == 403
                ? "Warmup history needs the View analytics permission for the whole workspace."
                : error.localizedDescription
        }
    }

    /// Reads this mailbox's handling from the server's Warmbly Cloud link; a failure stays unknown, never local.
    func loadCloud(_ api: APIClient) async {
        _ = await checkCloudOwnership(api)
    }

    /// Fresh read of Cloud handling before a disconnect is confirmed and sent; a superseded read answers `.checking`, never authorizing.
    @discardableResult
    func checkCloudOwnership(_ api: APIClient) async -> MailboxCloudOwnership {
        await readCloudOwnership(api) ?? .checking
    }

    /// This read's ownership, or nil when it no longer describes what the screen holds.
    private func readCloudOwnership(_ api: APIClient) async -> MailboxCloudOwnership? {
        cloudGeneration += 1
        let generation = cloudGeneration
        guard access.cloud else {
            cloudOwnership = access.selfHosted == false ? .notApplicable : .hidden
            cloudLink = nil
            return cloudOwnership
        }
        let asked = owner
        let id = mailboxID
        if !cloudOwnership.isKnown { cloudOwnership = .checking }
        let read = (try? await bound(as: asked) { await MailboxCloudLink.read(api) }) ?? MailboxCloudLink.Read.failed("The workspace changed.")
        guard generation == cloudGeneration, asked == owner, access.cloud else { return nil }
        if case .linked(let link) = read { cloudLink = link } else if case .unlinked = read { cloudLink = nil }
        let next = MailboxCloudLink.ownership(read, id: id)
        cloudOwnership = next
        return next
    }

    func runAuthCheck(_ api: APIClient) async {
        isCheckingAuth = true
        defer { isCheckingAuth = false }
        let id = account.id
        do {
            let result: AuthCheckResult = try await bound { try await api.get("emails/\(id)/auth-check") }
            withAnimation { authCheck = result }
        } catch {
            if Self.isScopeCancel(error) { return }
            actionError = error.localizedDescription
        }
    }

    // MARK: Writes that may need a fresh sign-in (run through WorkspaceAction)

    /// Re-runs the DNS check and records the verdict, which lifts the cold-send and warmup gate.
    func recordAuthCheck(_ api: APIClient) async throws {
        let result: AuthCheckResult = try await api.post("emails/\(account.id)/auth-check")
        withAnimation { authCheck = result }
        await loadAnalytics(api)
    }

    /// Who warms this mailbox and the state its lifecycle controls were chosen from.
    var warmupReview: MailboxWarmupLifecycleReview {
        let owner = warmupOwner
        return MailboxWarmupLifecycleReview(
            owner: owner,
            local: owner == .local ? account.warmupState : nil,
            cloud: owner == .cloud || owner == .settling ? cloudRow.map(CloudWarmupActivity.init) : nil
        )
    }

    /// Sends a confirmed lifecycle change to the reviewed id only after a re-read shows nothing reviewed moved; Cloud results are read back from Cloud.
    func warmupLifecycle(_ api: APIClient, _ action: String, reviewed: MailboxWarmupLifecycleReview) async throws {
        let id = mailboxID
        let asked = owner
        guard access.manage else {
            throw WorkspaceIssue("Changing warmup needs the Manage mailboxes permission in this workspace, so nothing was sent.")
        }
        let fresh = try await adoptFresh(api, asked: asked)
        let ownership = await readCloudOwnership(api)
        guard asked == owner, access.manage else { throw WorkspaceIssue(MailboxRecordCopy.staleScope) }
        guard ownership != nil else {
            throw WorkspaceIssue("Warmbly couldn't confirm whether Warmbly Cloud warms this mailbox, so nothing was changed. Try again once it can be checked.")
        }
        guard warmupReview == reviewed, reviewed.owner != .unknown else {
            throw WorkspaceIssue(warmupOwner == .unknown
                ? "Warmbly couldn't confirm whether Warmbly Cloud warms this mailbox, so nothing was changed. Try again once it can be checked."
                : "This mailbox's warmup changed since you confirmed, so nothing was sent. Review it and try again.")
        }
        guard reviewed.owner != .settling else {
            throw WorkspaceIssue(settlingReason ?? "Warmbly Cloud is still settling this mailbox, so nothing was sent. Check again in a moment.")
        }
        guard reviewed.owner != .cloud || action == "pause" || action == "resume" else {
            throw WorkspaceIssue("Warmbly Cloud warms this mailbox, so it's paused or resumed here and stopped by removing it from Warmbly Cloud. Nothing was sent.")
        }
        // Cloud's own report has to allow it, so an unreported or switched-off Cloud mailbox gets nothing.
        if reviewed.owner == .cloud {
            let activity = reviewed.cloud
            let allowed = action == "pause" ? activity?.pausable == true && activity?.resumes == false : activity?.resumes == true
            guard allowed else {
                throw WorkspaceIssue("Warmbly Cloud's report doesn't allow that change right now, so nothing was sent. Check Warmbly Cloud again.")
            }
        }
        // A local start or resume needs the mailbox switched on, checked on the fresh row on every run.
        if reviewed.owner == .local, action == "start" || action == "resume", fresh.status != nil, fresh.status != "active" {
            throw WorkspaceIssue("This mailbox was switched off since you confirmed, so nothing was sent. Switch it on first.")
        }
        let updated: EmailAccount = try await bound(as: asked) { try await api.post("emails/\(id)/warmup/\(action)") }
        guard asked == owner else { throw WorkspaceIssue("The workspace changed after the change was sent, so it isn't confirmed here.") }
        guard accepts(updated) else { throw WorkspaceIssue(MailboxRecordCopy.unconfirmedWrite) }
        apply(updated)
        if reviewed.owner == .cloud {
            await checkCloudOwnership(api)
            if asked == owner {
                let now = cloudOwnership.isEnrolled ? cloudRow.map(CloudWarmupActivity.init) : nil
                let shown = action == "pause" ? now == .paused : (now == .active || now == .receiveOnly)
                if !shown {
                    actionError = "Warmbly Cloud was sent the \(action), but its report doesn't show it yet"
                        + (now.map { " (it reads \($0.title.lowercased()))" } ?? "")
                        + ". Refresh in a moment to check. Sending it again isn't needed."
                }
            }
        }
        await loadBanStatus(api)
        await loadAnalytics(api)
    }

    /// Re-reads before a reviewed write; refused for a stale scope, another mailbox, or a write that landed while the read was out.
    private func adoptFresh(_ api: APIClient, asked: WorkspaceOwner?) async throws -> EmailAccount {
        let id = mailboxID
        rowGeneration += 1
        let epoch = writeEpoch
        let fresh: EmailAccount = try await bound(as: asked) { try await api.get("emails/\(id)") }
        guard asked == owner, access.manage else { throw WorkspaceIssue(MailboxRecordCopy.staleScope) }
        guard accepts(fresh) else { throw WorkspaceIssue(MailboxRecordCopy.mismatchedRead) }
        guard epoch == writeEpoch else {
            throw WorkspaceIssue("This mailbox changed while it was being checked, so nothing was sent. Review it and try again.")
        }
        writeEpoch += 1
        confirmed = fresh
        rowEdited = true
        rowIssue = nil
        recompute()
        return fresh
    }

    /// A write through the serialized queue; it throws so a `WorkspaceAction` can ask for a fresh sign-in.
    func patch(_ api: APIClient, _ body: MailboxUpdateBody) async throws {
        try await patchQueued(api, body)
    }

    /// Sent for the member who asked, once earlier writes answer; an answer for another mailbox is never adopted.
    private func patchQueued<B: Encodable>(_ api: APIClient, _ body: B) async throws {
        let id = mailboxID
        let asked = owner
        var failure: Error?
        await enqueue({ [self] in
            do {
                let updated: EmailAccount = try await bound(as: asked) { try await api.patch("emails/\(id)", body: body) }
                guard asked == owner else {
                    failure = WorkspaceIssue("The workspace changed after the change was sent, so it isn't confirmed here.")
                    return
                }
                guard accepts(updated) else {
                    failure = WorkspaceIssue(MailboxRecordCopy.unconfirmedWrite)
                    return
                }
                finish([], server: updated)
            } catch {
                failure = error
            }
        }, stale: {
            failure = WorkspaceIssue(MailboxRecordCopy.staleScope)
        })
        if let failure { throw failure }
    }

    /// Saves a reviewed warmup change; refused when the row or its Cloud handling moved since it was reviewed.
    func saveWarmupSettings(_ api: APIClient, _ body: MailboxUpdateBody, reviewed: MailboxWarmupSnapshot, owner expected: MailboxWarmupOwner) async throws {
        let asked = owner
        guard expected == .local || expected == .cloud else {
            throw WorkspaceIssue(settlingReason ?? "Warmbly couldn't confirm whether Warmbly Cloud warms this mailbox, so nothing was saved. Try again once it can be checked.")
        }
        let fresh = try await adoptFresh(api, asked: asked)
        guard MailboxWarmupSnapshot(fresh) == reviewed else {
            throw WorkspaceIssue("These warmup settings changed elsewhere while you were editing. The sheet now shows the latest values; review them and save again.")
        }
        if access.cloud {
            let ownership = await readCloudOwnership(api)
            guard asked == owner, access.manage else { throw WorkspaceIssue(MailboxRecordCopy.staleScope) }
            guard ownership != nil else {
                throw WorkspaceIssue("Warmbly couldn't confirm whether Warmbly Cloud warms this mailbox, so nothing was saved. Try again once it can be checked.")
            }
        }
        guard warmupOwner == expected else {
            throw WorkspaceIssue(warmupOwner == .unknown
                ? "Warmbly couldn't confirm whether Warmbly Cloud warms this mailbox, so nothing was saved. Try again once it can be checked."
                : warmupOwner == .settling
                ? "\(settlingReason ?? "Warmbly Cloud is still settling this mailbox.") Nothing was saved."
                : "Whether Warmbly Cloud warms this mailbox changed while you were editing, so nothing was saved. Review the settings again.")
        }
        try await patchQueued(api, body)
        await loadAnalytics(api)
        if expected == .cloud { await loadCloud(api) }
    }

    func setStatus(_ api: APIClient, on: Bool) async throws {
        try await patch(api, MailboxUpdateBody(status: on ? "active" : "inactive"))
        await loadAnalytics(api)
    }

    /// Diagnostic participation and its shared caps; refused for a Cloud-warmed mailbox, whose participation Cloud keeps.
    func setParticipation(_ api: APIClient, _ body: MailboxParticipationBody) async throws {
        let asked = owner
        if access.cloud {
            let ownership = await readCloudOwnership(api)
            guard asked == owner, access.manage else { throw WorkspaceIssue(MailboxRecordCopy.staleScope) }
            guard ownership != nil else {
                throw WorkspaceIssue("Warmbly couldn't confirm whether Warmbly Cloud warms this mailbox, so nothing was saved. Try again once it can be checked.")
            }
        }
        guard warmupOwner != .settling, !isCloudManaged else {
            throw WorkspaceIssue(settlingReason.map { "\($0) Nothing was saved." }
                ?? "Warmbly Cloud warms this mailbox, so its participation is changed from its Warmbly Cloud page. Nothing was saved.")
        }
        try await patchQueued(api, body)
    }

    func setHold(_ api: APIClient, _ hold: Bool) async throws {
        let state: MailboxSendLifecycle = try await api.post("emails/\(account.id)/\(hold ? "hold" : "release")")
        if var current = analytics {
            current.sendLifecycle = state
            withAnimation { analytics = current }
        }
        await loadAnalytics(api)
    }

    func resumeSending(_ api: APIClient) async throws -> MailboxSendPauseRelease {
        let result: MailboxSendPauseRelease = try await api.post("emails/\(account.id)/resume-sending")
        await loadAnalytics(api)
        return result
    }

    func setDirectTracking(_ api: APIClient, _ enabled: Bool) async throws {
        let _: WorkspaceValue = try await api.patch("emails/\(account.id)/direct-tracking", body: ["enabled": enabled])
        adopt { $0.trackDirectMail = enabled }
    }

    func setPremiumPoolPreference(_ api: APIClient, _ preference: String) async throws {
        let _: WorkspaceValue = try await api.patch("emails/\(account.id)/premium-pool", body: ["preference": preference])
        adopt { $0.premiumPoolPreference = preference }
    }

    func saveTrackingDomain(_ api: APIClient, _ domain: String) async throws {
        let result: MailboxTrackingDomain = try await api.request(.patch, "emails/\(account.id)/track", query: ["domain": domain])
        tracking = result
        adopt {
            $0.trackingDomain = result.trackingDomain
            $0.trackingDomainVerified = result.trackingDomainVerified
        }
    }

    func verifyTrackingDomain(_ api: APIClient) async throws {
        let result: MailboxTrackingDomain = try await api.post("emails/\(account.id)/track/verify")
        tracking = result
        adopt { $0.trackingDomainVerified = result.trackingDomainVerified }
    }

    /// Without a tag the server issues a new random one.
    func setFilterTag(_ api: APIClient, _ tag: String?) async throws {
        let body: [String: String] = tag.map { ["tag": $0] } ?? [:]
        let result: MailboxFilterTag = try await api.request(
            .put, "emails/\(account.id)/warmup-filter-tag",
            bodyData: try APIClient.encoder.encode(body),
            idempotencyKey: UUID().uuidString
        )
        filterTag = result
    }

    func clearFilterTag(_ api: APIClient) async throws {
        let result: MailboxFilterTag = try await api.delete("emails/\(account.id)/warmup-filter-tag")
        filterTag = result
    }

    func saveBehavior(_ api: APIClient, _ value: MailboxSendingBehavior) async throws {
        let saved: MailboxSendingBehavior = try await api.request(
            .put, "emails/\(account.id)/behavior", bodyData: try APIClient.encoder.encode(value.patch)
        )
        behavior = saved
        plan = try? await api.get("emails/\(account.id)/behavior/plan")
    }

    /// Applies only this member's changes over a fresh read, keeping folders others skipped or this screen never listed.
    func changeSkipFolders(_ api: APIClient, adding: [String], removing: [String]) async throws {
        guard access.manage else { throw WorkspaceIssue("Your role can't change which folders sync.") }
        let id = account.id
        let fresh: MailboxSyncStatus = try await bound { try await api.get("emails/\(id)/sync") }
        var next = (fresh.skipFolders ?? []).filter { !MailboxSkipFolderRules.contains(removing, $0) }
        for name in adding where !MailboxSkipFolderRules.contains(next, name) { next.append(name) }
        guard next.count <= MailboxSkipFolderRules.maxFolders else {
            throw WorkspaceIssue("At most \(MailboxSkipFolderRules.maxFolders) folders can be skipped. Turn some back on first.")
        }
        let _: WorkspaceValue = try await bound { try await api.put("emails/\(id)/sync", body: ["skip_folders": next]) }
        await loadSync(api)
    }

    /// Re-reads send-as addresses from the provider; importing the signature overwrites the stored one.
    func refreshIdentity(_ api: APIClient, importSignature: Bool) async throws {
        let value: MailboxSendIdentity = try await api.post(
            "emails/\(account.id)/identity/refresh", body: ["import_signature": importSignature]
        )
        identity = value
        if importSignature { await loadAccount(api) }
    }

    /// Runs a live connection test; changes nothing.
    func checkCertificates(_ api: APIClient) async throws {
        let value: MailboxCertificates = try await api.post("emails/onboarding/smtp-imap/\(account.id)/certificates/check")
        certificates = value
    }

    /// Pins exactly the fingerprints the owner compared, after a test against them.
    func confirmCertificates(_ api: APIClient, smtpPin: String?, imapPin: String?) async throws {
        var body: [String: String] = [:]
        if let smtpPin { body["smtp_pin"] = smtpPin }
        if let imapPin { body["imap_pin"] = imapPin }
        let value: MailboxCertificates = try await api.post(
            "emails/onboarding/smtp-imap/\(account.id)/certificates/confirm", body: body
        )
        certificates = value
    }

    func appeal(_ api: APIClient, reason: String) async throws {
        let _: MailboxAppealResponse = try await api.post("emails/\(account.id)/warmup/appeal", body: ["reason": reason])
        await loadBanStatus(api)
    }

    // MARK: Optimistic edits

    /// Optimistic PATCH: shown at once and kept over arriving rows until it answers; a failure rolls back only this change.
    func update(_ api: APIClient, body: MailboxUpdateBody, mutate: @escaping (inout EmailAccount) -> Void) async {
        rowEdited = true
        let edit = addEdit(mutate)
        await sendEdits(api, [edit], body: body)
    }

    /// One queued PATCH: a stale scope drops it unsent, and an answer for another mailbox or workspace undoes only these edits.
    private func sendEdits(_ api: APIClient, _ ids: [Int], body: MailboxUpdateBody) async {
        let id = mailboxID
        let asked = owner
        await enqueue({ [self] in
            do {
                let updated: EmailAccount = try await bound(as: asked) { try await api.patch("emails/\(id)", body: body) }
                guard asked == owner else { return }
                guard accepts(updated) else {
                    finish(ids, server: nil)
                    actionError = MailboxRecordCopy.unconfirmedWrite
                    return
                }
                finish(ids, server: updated)
            } catch {
                guard asked == owner else { return }
                finish(ids, server: nil)
                if !Self.isScopeCancel(error) { actionError = error.localizedDescription }
            }
        }, stale: { [self] in
            finish(ids, server: nil)
        })
    }

    /// Stepper taps show at once and coalesce into one PATCH after 600ms of quiet; a failure rolls back only that burst.
    func updateDebounced(
        _ api: APIClient,
        mutateBody: (inout MailboxUpdateBody) -> Void,
        mutate: @escaping (inout EmailAccount) -> Void
    ) async {
        rowEdited = true
        mutateBody(&burstBody)
        burstEdits.append(addEdit(mutate))
        burstTask?.cancel()
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(600))
            } catch {
                return
            }
            await self?.flushBurst(api)
        }
        burstTask = task
        await task.value
    }

    /// Sends the open burst now, e.g. when the screen goes away.
    func flushPendingEdits(_ api: APIClient) {
        guard !burstEdits.isEmpty else { return }
        burstTask?.cancel()
        Task { await flushBurst(api) }
    }

    private func flushBurst(_ api: APIClient) async {
        guard !burstEdits.isEmpty else { return }
        let ids = burstEdits
        let body = burstBody
        burstEdits = []
        burstBody = MailboxUpdateBody()
        burstTask = nil
        await sendEdits(api, ids, body: body)
    }

    // MARK: Disconnect

    /// DELETE /emails/:id (204). Throws so a reauth can retry it.
    func deleteAccount(_ api: APIClient) async throws {
        let _: EmptyBody = try await api.delete("emails/\(account.id)")
    }
}

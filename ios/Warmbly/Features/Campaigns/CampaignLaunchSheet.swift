import SwiftUI

/// How a start from the launch review ended.
enum CampaignStartOutcome: Equatable {
    case started(waitingForLeads: Bool)
    /// Refused because the list looks likely to bounce; only an explicit second confirmation sends the acknowledgement.
    case listRisk(String)
    case refused(String)
    /// The campaign moved since it was reviewed; nothing was sent.
    case changed(String)
    /// The campaign couldn't be checked again right before the start; nothing was sent.
    case unchecked(String)
    /// No answer came back, so whether it started is unknown until the status is read.
    case unknown(String)
    /// The member, workspace, sign-in, server or access changed since the review opened; nothing was sent.
    case outdated
    case cancelled

    static let unknownMessage = "Warmbly didn't answer, so it isn't known whether the campaign started. Check its status below before you try again."

    /// What a failed `POST /campaigns/:id/start` means, in words a member can act on.
    static func after(_ error: Error, acknowledged: Bool) -> CampaignStartOutcome {
        switch error {
        case is CancellationError:
            return .unknown(unknownMessage)
        case RequestScopeError.signedOut:
            return .cancelled
        case is RequestScopeError:
            return .outdated
        case is URLError:
            return .unknown(unknownMessage)
        case let failure as APIError:
            if !acknowledged, failure.code == "list_bounce_risk" { return .listRisk(failure.localizedDescription) }
            switch failure {
            case .network, .decoding:
                return .unknown(unknownMessage)
            case let .server(status, _) where status >= 500 || status == 408:
                return .unknown(unknownMessage)
            case .rateLimited:
                return .refused("Too many requests just now, so nothing started. Wait a moment and try again.")
            case let .server(status, _) where status == 404:
                return .refused("This campaign was deleted or is no longer in this workspace.")
            case .unauthorized:
                return .refused("Your sign-in expired, so nothing started. Sign in again, then review the start again.")
            case let .server(_, payload) where ["organization_suspended", "organization_cancelled"].contains(failure.code ?? ""):
                return .refused(payload?.message ?? "This workspace is paused by the partner that bills it, so sending waits until it is resumed.")
            default:
                return .refused(failure.localizedDescription)
            }
        default:
            return .refused(error.localizedDescription)
        }
    }
}

/// One start the member opened a review for, fixed to the campaign, sign-in, server, member and workspace it was opened under.
struct CampaignLaunchRequest: Identifiable {
    let id = UUID()
    let campaign: Campaign
    let scope: CampaignWriteScope
    let origin: String
    let ask: WorkspaceAsk<String>

    /// Takes the sign-in the request is for; nil when nothing is bound or the workspace moved while asking.
    @MainActor static func make(_ campaign: Campaign, api: APIClient, session: SessionStore) async -> CampaignLaunchRequest? {
        guard let owner = session.workspaceOwner else { return nil }
        let origin = APIClient.originKey()
        let ask = WorkspaceAsk(campaign.id, message: "Start \(campaign.name)?", session: session)
        let identity = await api.identity
        guard ask.current(session), owner == session.workspaceOwner, origin == APIClient.originKey() else { return nil }
        return CampaignLaunchRequest(campaign: campaign, scope: CampaignWriteScope(owner: owner, identity: identity), origin: origin, ask: ask)
    }

    /// Whether the member, workspace, server and role it was opened under still hold and may still start campaigns.
    @MainActor func allowed(_ session: SessionStore) -> Bool {
        ask.current(session) && scope.owner == session.workspaceOwner && origin == APIClient.originKey()
            && CampaignAccess(session: session).start
    }
}

/// What the member reviewed, compared again with the server right before the start goes out.
struct CampaignLaunchReviewed: Equatable, Sendable {
    let campaign: Campaign
    /// Nil when the steps couldn't be read, so they aren't compared.
    let steps: [Step]?
    /// Nil when the senders weren't readable, so they aren't compared.
    let senders: [Sender]?

    struct Step: Equatable, Sendable {
        let id: String
        let position: Int?
        let kind: String
        let waitAfter: Int?
        let subject: String?
        let actionType: String?
        let channel: String?
        let updatedAt: Date?
    }

    struct Sender: Equatable, Sendable {
        let id: String
        let enabled: Bool
    }

    static func steps(_ list: [CampaignStep]) -> [Step] {
        list.map {
            Step(id: $0.id, position: $0.position, kind: $0.stepKind, waitAfter: $0.waitAfter, subject: $0.subject,
                 actionType: $0.action?.type, channel: $0.action?.data.object("social").text("channel"), updatedAt: $0.updatedAt)
        }
        .sorted { ($0.position ?? 0, $0.id) < ($1.position ?? 0, $1.id) }
    }

    static func senders(_ list: [CampaignSender]) -> [Sender] {
        list.map { Sender(id: $0.emailAccountID, enabled: $0.enabled != false) }.sorted { $0.id < $1.id }
    }

    /// What moved between the reviewed row and a fresh one, in words; empty when nothing the launch relies on did.
    static func changes(from a: Campaign, to b: Campaign) -> [String] {
        guard a.id == b.id else { return ["the campaign itself"] }
        var out: [String] = []
        if a.status != b.status { out.append("its status") }
        let schedule: [Bool] = [
            a.timezone != b.timezone, a.days != b.days, a.startTime != b.startTime, a.endTime != b.endTime,
            a.startDate != b.startDate, a.endDate != b.endDate, a.scheduleWindows != b.scheduleWindows,
        ]
        if schedule.contains(true) { out.append("the schedule") }
        let pool: [Bool] = [
            a.senderStrategy != b.senderStrategy, Set(a.emailTags ?? []) != Set(b.emailTags ?? []),
            a.rotationMode != b.rotationMode, a.espMatchMode != b.espMatchMode,
            a.espRules != b.espRules,
        ]
        if pool.contains(true) { out.append("the senders") }
        // Absent means the social read failed, never none, so only two real lists are compared.
        if let before = a.socialAccountIDs, let after = b.socialAccountIDs, Set(before) != Set(after) {
            out.append("the social accounts")
        }
        let limits: [Bool] = [
            a.dailyLimit != b.dailyLimit, a.maxNewLeadsPerDay != b.maxNewLeadsPerDay, a.rampEnabled != b.rampEnabled,
            a.rampStart != b.rampStart, a.rampIncrement != b.rampIncrement, a.rampCeiling != b.rampCeiling,
            a.allocation != b.allocation,
        ]
        if limits.contains(true) { out.append("the sending limits") }
        let settings: [Bool] = [
            a.entryDelayMinutes != b.entryDelayMinutes, a.continuous != b.continuous, a.reviewLeads != b.reviewLeads,
            a.openTracking != b.openTracking, a.linkTracking != b.linkTracking, a.stopOnReply != b.stopOnReply,
            a.textOnly != b.textOnly, a.riskyEmails != b.riskyEmails, a.unsubscribeHeader != b.unsubscribeHeader,
            a.guardrailEnabled != b.guardrailEnabled,
            a.contactOrderBy != b.contactOrderBy, a.contactOrderDir != b.contactOrderDir, a.cc != b.cc, a.bcc != b.bcc,
            a.trackingDomain != b.trackingDomain,
        ]
        // The row's revision catches an edit to anything not named above.
        if settings.contains(true) || (out.isEmpty && a.updatedAt != b.updatedAt) { out.append("its settings") }
        return out
    }
}

/// One deliberate press of Start or Start anyway, carrying the review it was pressed on.
struct CampaignLaunchAttempt {
    let reviewed: CampaignLaunchReviewed
    let acknowledgeRisk: Bool
    /// Role, sign-in, server, member and workspace, read again right before anything is posted.
    let allowed: @MainActor () -> Bool
}

/// The one way an individual start goes out: checks the campaign again, then posts, refusing when anything moved.
enum CampaignLaunchGuard {
    private enum Check {
        case same
        case changed(String)
        case failed(String)
    }

    nonisolated static func bound<T: Sendable>(_ scope: CampaignWriteScope, _ body: @Sendable () async throws -> T) async throws -> T {
        try await WorkspaceContext.$identity.withValue(scope.identity) {
            try await WorkspaceContext.$owner.withValue(scope.owner) { try await body() }
        }
    }

    @MainActor static func run(_ api: APIClient, scope: CampaignWriteScope, attempt: CampaignLaunchAttempt) async -> CampaignStartOutcome {
        let reviewed = attempt.reviewed
        let id = reviewed.campaign.id
        guard !Task.isCancelled else { return .cancelled }
        guard attempt.allowed() else { return .outdated }
        guard await api.identity == scope.identity, attempt.allowed() else { return .outdated }
        let check: Check
        do {
            check = try await verify(api, reviewed: reviewed, scope: scope)
        } catch RequestScopeError.signedOut {
            return .cancelled
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .outdated
        }
        switch check {
        case let .changed(message): return .changed(message)
        case let .failed(message): return .unchecked(message)
        case .same: break
        }
        guard !Task.isCancelled else { return .cancelled }
        guard await api.identity == scope.identity, attempt.allowed() else { return .outdated }
        let acknowledge = attempt.acknowledgeRisk
        do {
            let waiting: Bool = try await bound(scope) {
                if acknowledge {
                    return try await api.change(.post, "campaigns/\(id)/start", ["acknowledge_list_risk": .bool(true)])
                        .record.flag("waiting_for_leads")
                }
                let answer: CampaignActionResponse = try await api.post("campaigns/\(id)/start")
                return answer.waitingForLeads ?? false
            }
            return .started(waitingForLeads: waiting)
        } catch {
            return CampaignStartOutcome.after(error, acknowledged: acknowledge)
        }
    }

    /// Reads the row, and the steps and senders the review compared, again; nothing expensive runs twice.
    nonisolated private static func verify(_ api: APIClient, reviewed: CampaignLaunchReviewed, scope: CampaignWriteScope) async throws -> Check {
        let id = reviewed.campaign.id
        async let row = readCampaign(api, id: id, scope: scope)
        async let steps = readSteps(api, id: id, scope: scope, wanted: reviewed.steps != nil)
        async let senders = readSenders(api, id: id, scope: scope, wanted: reviewed.senders != nil)
        do {
            let (fresh, freshSteps, freshSenders) = try await (row, steps, senders)
            guard fresh.id == id else { return .changed(changedMessage(reviewed.campaign.name, ["the campaign itself"])) }
            var moved = CampaignLaunchReviewed.changes(from: reviewed.campaign, to: fresh)
            if let before = reviewed.steps, let after = freshSteps.map({ CampaignLaunchReviewed.steps($0) }), before != after {
                moved.append("the steps")
            }
            if let before = reviewed.senders, let after = freshSenders.map({ CampaignLaunchReviewed.senders($0) }), before != after {
                moved.append("the sender list")
            }
            return moved.isEmpty ? .same : .changed(changedMessage(fresh.name, moved))
        } catch {
            if error is CancellationError || error is RequestScopeError { throw error }
            return .failed("The campaign couldn't be checked again just before starting, so nothing was sent. \(CampaignLaunchReview.readFailure(error))")
        }
    }

    nonisolated private static func readCampaign(_ api: APIClient, id: String, scope: CampaignWriteScope) async throws -> Campaign {
        try await bound(scope) { try await api.get("campaigns/\(id)") }
    }

    nonisolated private static func readSteps(_ api: APIClient, id: String, scope: CampaignWriteScope, wanted: Bool) async throws -> [CampaignStep]? {
        guard wanted else { return nil }
        let list: [CampaignStep] = try await bound(scope) { try await api.get("campaigns/\(id)/steps") }
        return list
    }

    nonisolated private static func readSenders(_ api: APIClient, id: String, scope: CampaignWriteScope, wanted: Bool) async throws -> [CampaignSender]? {
        guard wanted else { return nil }
        let page: CampaignSendersPage = try await bound(scope) { try await api.get("campaigns/\(id)/senders") }
        return page.data ?? []
    }

    nonisolated private static func changedMessage(_ name: String, _ moved: [String]) -> String {
        let list = moved.count > 1 ? moved.dropLast().joined(separator: ", ") + " and " + (moved.last ?? "") : (moved.first ?? "")
        return "\(name) changed since you reviewed it (\(list)), so nothing was sent. Check the fresh review below, then start again if it still looks right."
    }
}

/// `POST /campaigns/:id/preflight` (models.PreflightReport).
struct CampaignPreflightCheck: Decodable, Sendable, Identifiable {
    var key: String
    var passed: Bool?
    var severity: String?
    var message: String?
    var remediation: String?
    var id: String { key }
    var isBlocking: Bool { severity == "error" }
}

struct CampaignPreflightReport: Decodable, Sendable {
    var passed: Bool?
    var score: Int?
    var checks: [CampaignPreflightCheck]?
}

/// `GET /campaigns/:id/social-accounts`.
struct CampaignSocialAccountIDs: Decodable, Sendable {
    var accountIDs: [String]?
    enum CodingKeys: String, CodingKey { case accountIDs = "account_ids" }
}

/// One part of the review: each loads, fails and retries on its own, and a part the member may not read says so.
enum CampaignReviewPart<Value> {
    case loading
    case loaded(Value)
    case failed(String)
    /// Not readable with this access; never shown as zero or none.
    case hidden(String)

    var value: Value? {
        if case let .loaded(value) = self { return value }
        return nil
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }
}

/// The campaign's sender pool as listed; the strategy and tags come from the campaign row read in the same review.
struct CampaignLaunchSenders {
    var enabled: [String]
    var disabled: Int
    var marks: [CampaignLaunchReviewed.Sender]
}

/// The social readiness the server's own data shows for the campaign's social steps.
struct CampaignLaunchSocial {
    /// Channels the steps use, in step order.
    var channels: [String]
    /// Accounts per channel among the campaign's social senders; nil when the account list could not be read.
    var ready: [String: Int]?
    var unknownReason: String?
    /// The campaign's own accounts on those channels, for today's estimate; empty when unread.
    var accounts: [Account] = []

    struct Account: Identifiable {
        let id: String
        let name: String
    }

    var missing: [String] {
        guard let ready else { return [] }
        return channels.filter { (ready[$0] ?? 0) == 0 }
    }
}

@MainActor
@Observable
final class CampaignLaunchReview {
    private(set) var campaign: CampaignReviewPart<Campaign> = .loading
    private(set) var steps: CampaignReviewPart<[CampaignStep]> = .loading
    private(set) var senders: CampaignReviewPart<CampaignLaunchSenders> = .loading
    private(set) var leads: CampaignReviewPart<Int> = .loading
    private(set) var preflight: CampaignReviewPart<CampaignPreflightReport> = .loading
    private(set) var social: CampaignReviewPart<CampaignLaunchSocial>?
    /// Set only once every allowed read has finished and the campaign itself was read; Start needs it.
    private(set) var reviewed: CampaignLaunchReviewed?
    /// Bumped whenever the review starts reading again, so anything decided on the old one is dropped.
    private(set) var round = 0

    @ObservationIgnored private var generation = 0

    /// What the member may read, taken once when the review opens.
    struct Reads {
        var senders: Bool
        var leads: Bool
        var analytics: Bool
        var preflight: Bool
        var socialAccounts: Bool

        @MainActor init(_ access: CampaignAccess) {
            senders = access.readExtras
            leads = access.readLeads
            analytics = access.readAnalytics
            preflight = access.preflight
            socialAccounts = access.readSocialAccounts
        }
    }

    /// A failed read in words that never claim a start was tried.
    nonisolated static func readFailure(_ error: Error) -> String {
        switch error {
        case RequestScopeError.workspaceChanged, RequestScopeError.serverChanged:
            return "The workspace or server changed, so this review no longer applies."
        case is URLError:
            return "Warmbly couldn't be reached. Check your connection and retry."
        case let failure as APIError:
            switch failure {
            case .network: return "Warmbly couldn't be reached. Check your connection and retry."
            case .rateLimited: return "Too many requests just now. Wait a moment and retry."
            case .decoding: return "The answer couldn't be read. Retry in a moment."
            case .unauthorized: return "Your sign-in expired. Sign in again to review this campaign."
            case let .server(status, _) where status == 404: return "This campaign was deleted or is no longer in this workspace."
            case let .server(status, _) where status >= 500 || status == 408: return "Warmbly couldn't load this just now. Retry in a moment."
            default: return failure.localizedDescription
            }
        default:
            return error.localizedDescription
        }
    }

    /// A read refused by role or scope is hidden, anything else failed with a retry.
    private static func failure<T>(_ error: Error, hidden: String = "Not visible with your access.") -> CampaignReviewPart<T> {
        if case let .server(status, _)? = error as? APIError, status == 403 { return .hidden(hidden) }
        return .failed(readFailure(error))
    }

    func load(_ api: APIClient, request: CampaignLaunchRequest, reads: Reads) async {
        generation += 1
        round += 1
        let gen = generation
        reviewed = nil
        campaign = .loading
        steps = .loading
        senders = reads.senders ? .loading : .hidden("Not visible with your access.")
        leads = reads.leads || reads.analytics ? .loading : .hidden("Not visible with your access.")
        preflight = reads.preflight ? .loading : .hidden("Pre-send checks need full access to send campaigns. Starting still runs the server's own checks.")
        social = nil
        async let fresh: Void = loadCampaign(api, request: request, gen: gen)
        async let sequence: Void = loadSteps(api, request: request, gen: gen)
        async let pool: Void = reads.senders ? loadSenders(api, request: request, gen: gen) : ()
        async let count: Void = reads.leads || reads.analytics ? loadLeads(api, request: request, reads: reads, gen: gen) : ()
        async let checks: Void = reads.preflight ? loadPreflight(api, request: request, gen: gen) : ()
        _ = await (fresh, sequence, pool, count, checks)
        guard gen == generation else { return }
        await loadSocial(api, request: request, reads: reads, gen: gen)
        guard gen == generation, let row = campaign.value, row.id == request.campaign.id else { return }
        // Steps decide social readiness, so a failed read keeps Start off until it is retried.
        let stepMarks: [CampaignLaunchReviewed.Step]?
        switch steps {
        case let .loaded(list): stepMarks = CampaignLaunchReviewed.steps(list)
        case .hidden: stepMarks = nil
        case .loading, .failed: return
        }
        guard social?.isLoading != true else { return }
        reviewed = CampaignLaunchReviewed(campaign: row, steps: stepMarks, senders: senders.value?.marks)
    }

    /// Stops any answer still on its way from landing.
    func cancel() {
        generation += 1
        reviewed = nil
    }

    private func loadCampaign(_ api: APIClient, request: CampaignLaunchRequest, gen: Int) async {
        let id = request.campaign.id
        do {
            let fresh: Campaign = try await CampaignLaunchGuard.bound(request.scope) { try await api.get("campaigns/\(id)") }
            guard gen == generation else { return }
            campaign = fresh.id == id ? .loaded(fresh) : .failed("Warmbly answered with a different campaign. Retry.")
        } catch {
            guard gen == generation, CampaignReadFailure.classify(error) != .silent else { return }
            campaign = .failed(Self.readFailure(error))
        }
    }

    private func loadSteps(_ api: APIClient, request: CampaignLaunchRequest, gen: Int) async {
        let id = request.campaign.id
        do {
            let list: [CampaignStep] = try await CampaignLaunchGuard.bound(request.scope) { try await api.get("campaigns/\(id)/steps") }
            guard gen == generation else { return }
            steps = .loaded(list.sorted { ($0.position ?? 0) < ($1.position ?? 0) })
        } catch {
            guard gen == generation, CampaignReadFailure.classify(error) != .silent else { return }
            steps = Self.failure(error)
        }
    }

    private func loadSenders(_ api: APIClient, request: CampaignLaunchRequest, gen: Int) async {
        let id = request.campaign.id
        do {
            let page: CampaignSendersPage = try await CampaignLaunchGuard.bound(request.scope) { try await api.get("campaigns/\(id)/senders") }
            let list = page.data ?? []
            // Addresses for the enabled senders; best effort and bounded, an unnamed one shows as a mailbox.
            var names: [String: String] = [:]
            var wanted = Set(list.filter { $0.enabled != false }.map(\.emailAccountID))
            var cursor: String?
            var pages = 0
            while !wanted.isEmpty, pages < 5 {
                var query: [String: String?] = ["limit": "200"]
                if let cursor { query["cursor"] = cursor }
                let q = query
                guard let accounts: CampaignSenderAccountsPage = try? await CampaignLaunchGuard.bound(request.scope, { try await api.get("emails", query: q) }) else { break }
                for account in accounts.data ?? [] where wanted.contains(account.id) {
                    names[account.id] = account.email
                    wanted.remove(account.id)
                }
                pages += 1
                guard let next = accounts.pagination?.nextCursor, !next.isEmpty, next != cursor,
                      accounts.pagination?.hasMore != false else { break }
                cursor = next
            }
            guard gen == generation else { return }
            let enabled = list.filter { $0.enabled != false }
            senders = .loaded(CampaignLaunchSenders(
                enabled: enabled.map { names[$0.emailAccountID] ?? "Mailbox \($0.emailAccountID.prefix(8))" },
                disabled: list.count - enabled.count,
                marks: CampaignLaunchReviewed.senders(list)
            ))
        } catch {
            guard gen == generation, CampaignReadFailure.classify(error) != .silent else { return }
            senders = Self.failure(error)
        }
    }

    private func loadLeads(_ api: APIClient, request: CampaignLaunchRequest, reads: Reads, gen: Int) async {
        let id = request.campaign.id
        do {
            let total: Int?
            if reads.leads {
                total = try await CampaignLaunchGuard.bound(request.scope) { try await CampaignsStore.fetchLeadCounts(api, campaignID: id) }?.total
            } else {
                let analytics: CampaignAnalytics = try await CampaignLaunchGuard.bound(request.scope) { try await api.get("analytics/campaigns/\(id)") }
                total = analytics.summary?.totalContacts
            }
            guard gen == generation else { return }
            if let total {
                leads = .loaded(total)
            } else {
                leads = .failed("The lead count didn't come back.")
            }
        } catch {
            guard gen == generation, CampaignReadFailure.classify(error) != .silent else { return }
            leads = Self.failure(error)
        }
    }

    private func loadPreflight(_ api: APIClient, request: CampaignLaunchRequest, gen: Int) async {
        let id = request.campaign.id
        do {
            let report: CampaignPreflightReport = try await CampaignLaunchGuard.bound(request.scope) { try await api.post("campaigns/\(id)/preflight") }
            guard gen == generation else { return }
            preflight = .loaded(report)
        } catch {
            guard gen == generation, CampaignReadFailure.classify(error) != .silent else { return }
            preflight = Self.failure(error, hidden: "Your role can't run pre-send checks here. Starting still runs the server's own checks.")
        }
    }

    /// Social readiness for the steps' channels, from the campaign's social senders and the workspace's accounts.
    private func loadSocial(_ api: APIClient, request: CampaignLaunchRequest, reads: Reads, gen: Int) async {
        guard let list = steps.value else { return }
        var channels: [String] = []
        for step in list where step.stepKind == "action" && step.action?.type == "social" {
            let channel = step.action?.data.object("social").text("channel") ?? ""
            if !channel.isEmpty, !channels.contains(channel) { channels.append(channel) }
        }
        guard !channels.isEmpty else { return }
        social = .loading
        let id = request.campaign.id
        // Only this review's own read of the row counts; the row the review was opened from may be stale.
        var ids = campaign.value?.socialAccountIDs
        if ids == nil {
            let read: CampaignSocialAccountIDs? = try? await CampaignLaunchGuard.bound(request.scope) { try await api.get("campaigns/\(id)/social-accounts") }
            ids = read?.accountIDs
        }
        guard gen == generation else { return }
        guard let ids else {
            social = .loaded(CampaignLaunchSocial(channels: channels, ready: nil,
                                                  unknownReason: "The campaign's social accounts couldn't be read, so readiness isn't known."))
            return
        }
        guard reads.socialAccounts else {
            social = .loaded(CampaignLaunchSocial(channels: channels, ready: nil,
                                                  unknownReason: "Which networks have an account needs the Manage emails permission, so readiness isn't shown."))
            return
        }
        do {
            let rows = try await CampaignLaunchGuard.bound(request.scope) {
                try await WorkspaceQuery("social/accounts", query: ["limit": "100"]).fetchEvery(api).rows
            }
            guard gen == generation else { return }
            let chosen = Set(ids)
            var ready: [String: Int] = [:]
            for row in rows where chosen.contains(row.recordID) { ready[row.text("channel"), default: 0] += 1 }
            let accounts = rows.filter { chosen.contains($0.recordID) && channels.contains($0.text("channel")) }
                .map { CampaignLaunchSocial.Account(id: $0.recordID, name: $0.displayTitle) }
            social = .loaded(CampaignLaunchSocial(channels: channels, ready: ready, unknownReason: nil, accounts: accounts))
        } catch {
            guard gen == generation, CampaignReadFailure.classify(error) != .silent else { return }
            social = .loaded(CampaignLaunchSocial(channels: channels, ready: nil,
                                                  unknownReason: "Social accounts couldn't be read. \(Self.readFailure(error))"))
        }
    }
}

enum CampaignSocialNames {
    static func label(_ channel: String) -> String {
        switch channel {
        case "linkedin": "LinkedIn"
        case "instagram": "Instagram"
        case "whatsapp": "WhatsApp"
        case "telegram": "Telegram"
        case "facebook": "Facebook"
        default: channel.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// "LinkedIn, WhatsApp and Telegram"
    static func list(_ channels: [String], joiner: String = "and") -> String {
        let names = channels.map(label)
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " \(joiner) " + (names.last ?? "")
    }
}

/// The one review every individual start or resume goes through; Start stays off until every allowed read is back.
struct CampaignLaunchSheet: View {
    let request: CampaignLaunchRequest
    let launch: @MainActor (CampaignLaunchAttempt) async -> CampaignStartOutcome

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var review = CampaignLaunchReview()
    @State private var phase: Phase = .idle
    @State private var error: String?
    /// The server's bounce-risk warning, tied to the review it was given on; Start anyway asks once more.
    @State private var risk: RiskWarning?
    @State private var confirmRisk = false
    /// Held here, not by the row that opened it, which goes while the review reads again.
    @State private var allocating: Campaign?

    private enum Phase: Equatable {
        case idle, launching
        case done(waiting: Bool)
    }

    private struct RiskWarning: Equatable {
        let message: String
        let reviewed: CampaignLaunchReviewed
    }

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    /// The campaign as this review read it; nothing from the row it was opened from stands in.
    private var loaded: Campaign? { review.campaign.value }
    private var name: String { loaded?.name ?? request.campaign.name }

    private var social: CampaignLaunchSocial? { review.social?.value }
    private var socialBlocked: Bool { !(social?.missing.isEmpty ?? true) }

    /// A warning given on exactly the review still on screen; any refresh or change drops it.
    private var activeRisk: RiskWarning? {
        guard let risk, let reviewed = review.reviewed, risk.reviewed == reviewed else { return nil }
        return risk
    }

    private var blockingChecks: [CampaignPreflightCheck] {
        (review.preflight.value?.checks ?? []).filter { $0.passed == false && $0.isBlocking }
    }

    private var warningChecks: [CampaignPreflightCheck] {
        (review.preflight.value?.checks ?? []).filter { $0.passed == false && !$0.isBlocking }
    }

    var body: some View {
        NavigationStack {
            Group {
                if case let .done(waiting) = phase {
                    success(waiting: waiting)
                } else {
                    form
                }
            }
            .navigationTitle("Start campaign")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(phase == .idle ? "Cancel" : "Close") { close() }
                        .disabled(phase == .launching)
                }
            }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(phase == .launching)
        .task { await reload() }
        .onDisappear { review.cancel() }
        // A fresh or changed review drops any warning given on the old one.
        .onChange(of: review.round) {
            risk = nil
            confirmRisk = false
        }
        // Opened for one member, workspace and access; a change closes it before anything goes out.
        .onChange(of: env.session.shellIdentity) { leaveIfMoved() }
        .onChange(of: env.session.currentOrgID) { leaveIfMoved() }
        .confirmationDialog("Start anyway?", isPresented: $confirmRisk, titleVisibility: .visible) {
            Button("Start \(name) anyway") { start(acknowledgeRisk: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text((activeRisk?.message ?? "") + "\n\nStarting anyway can hurt the sending mailboxes' reputation.")
        }
    }

    // MARK: Review

    private var form: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(name)
                        .font(.headline)
                        .foregroundStyle(WTheme.ink)
                    if let loaded {
                        HStack(spacing: 6) {
                            LiveDot(color: loaded.statusInfo.tone.color, size: 6, pulsing: false)
                            Text("Now \(loaded.statusInfo.label)")
                                .font(.subheadline)
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                        if let reason = loaded.holdReason {
                            Text(reason)
                                .font(.footnote)
                                .foregroundStyle(WTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if review.campaign.isLoading {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Reading its current status")
                                .font(.subheadline)
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                }
                .padding(.vertical, 2)
                if case let .failed(message) = review.campaign {
                    retryRow("The campaign couldn't be read, so it can't be started yet. \(message)")
                }
            }

            Section("What runs") {
                sendersRow
                leadsRow
                stepsRow
                if let loaded {
                    LabeledContent("Daily cap") {
                        Text((loaded.dailyLimit ?? 0) > 0 ? "\(loaded.dailyLimit ?? 0) per mailbox a day" : "Mailbox limits only")
                    }
                    LabeledContent("Schedule") {
                        Text(loaded.scheduleSummary).multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Tracking", value: trackingSummary(loaded))
                    if loaded.reviewLeads == true {
                        Label("Each new lead waits for a member to approve its first email.", systemImage: "checklist")
                            .font(.footnote)
                    }
                    if let delay = loaded.entryDelayMinutes, delay > 0 {
                        Label("First emails wait \(StepMeta.duration(delay)) after each contact entered, so they may not go out today.",
                              systemImage: "hourglass")
                            .font(.footnote)
                    }
                } else if review.campaign.isLoading {
                    LabeledContent("Cap and schedule") { ProgressView().controlSize(.small) }
                }
            }

            if let part = review.social {
                socialSection(part)
            }

            if let loaded, let allocation = loaded.allocation {
                sharingSection(loaded, allocation)
            }

            preflightSection

            if let loaded {
                Section {
                    Text(changeSummary(loaded))
                        .font(.footnote)
                        .foregroundStyle(WTheme.inkSecondary)
                } header: {
                    Text("When it runs")
                }
            }

            if let error {
                Section {
                    Label {
                        Text(error).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WTheme.negative)
                    }
                    .font(.subheadline)
                }
            }
        }
        .listStyle(.insetGrouped)
        .safeAreaInset(edge: .bottom) { footer }
        .refreshable { await reload() }
        .navigationDestination(item: $allocating) { row in
            CampaignAllocationPage(campaign: row) { await reload() }
        }
    }

    /// Today's estimate for this campaign and the ones sharing its senders. Advice only: it never holds Start.
    private func sharingSection(_ campaign: Campaign, _ allocation: SenderAllocation) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(allocation.label).foregroundStyle(WTheme.ink)
                Text(SenderAllocation.note).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            if review.steps.value?.contains(where: \.isEmail) == true {
                CampaignCapacityForecast(campaignID: campaign.id)
            }
            ForEach(social?.accounts ?? []) { account in
                SocialLaunchForecast(campaignID: campaign.id, accountID: account.id, name: account.name)
            }
            if access.editCampaign {
                Button("Edit allocation") { allocating = campaign }
                    .disabled(phase != .idle)
            }
        } header: {
            Text("Shared senders")
        } footer: {
            if social?.accounts.isEmpty == false {
                Text("Social estimates use each sender's next available window and the saved campaign settings.")
            }
        }
    }

    @ViewBuilder
    private var sendersRow: some View {
        switch review.senders {
        case .loading:
            LabeledContent("Senders") { ProgressView().controlSize(.small) }
        case let .hidden(why):
            LabeledContent("Senders") { Text(why).foregroundStyle(WTheme.inkTertiary) }
        case let .failed(message):
            retryRow("Senders couldn't be read. \(message)")
        case let .loaded(pool):
            if let loaded {
                if loaded.senderStrategy == "explicit" {
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Senders", value: pool.enabled.isEmpty ? "None enabled" : "\(pool.enabled.count) mailbox\(pool.enabled.count == 1 ? "" : "es")")
                        if !pool.enabled.isEmpty {
                            Text(pool.enabled.prefix(4).joined(separator: ", ") + (pool.enabled.count > 4 ? " and \(pool.enabled.count - 4) more" : ""))
                                .font(.footnote)
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                        if pool.disabled > 0 {
                            Text("\(pool.disabled) paused in this campaign")
                                .font(.footnote)
                                .foregroundStyle(WTheme.inkTertiary)
                        }
                        if let tags = loaded.emailTags, !tags.isEmpty {
                            Text("Plus mailboxes tagged \(tags.joined(separator: ", "))")
                                .font(.footnote)
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                } else {
                    LabeledContent("Senders") {
                        Text((loaded.emailTags ?? []).isEmpty ? "Every active mailbox" : "Tagged \((loaded.emailTags ?? []).joined(separator: ", "))")
                            .multilineTextAlignment(.trailing)
                    }
                }
            } else {
                // Strategy and tags come only from this review's read of the campaign.
                LabeledContent("Senders") {
                    if review.campaign.isLoading { ProgressView().controlSize(.small) } else { Text("Unknown").foregroundStyle(WTheme.inkTertiary) }
                }
            }
        }
    }

    @ViewBuilder
    private var leadsRow: some View {
        switch review.leads {
        case .loading:
            LabeledContent("Leads") { ProgressView().controlSize(.small) }
        case let .hidden(why):
            LabeledContent("Leads") { Text(why).foregroundStyle(WTheme.inkTertiary) }
        case let .failed(message):
            retryRow("Lead count unavailable. \(message)")
        case let .loaded(total):
            LabeledContent("Leads now", value: total == 0 ? "None yet" : total.formatted())
        }
    }

    @ViewBuilder
    private var stepsRow: some View {
        switch review.steps {
        case .loading:
            LabeledContent("Steps") { ProgressView().controlSize(.small) }
        case let .hidden(why):
            LabeledContent("Steps") { Text(why).foregroundStyle(WTheme.inkTertiary) }
        case let .failed(message):
            retryRow("Steps couldn't be read, so social readiness isn't known and the campaign can't be started yet. \(message)")
        case let .loaded(list):
            let emails = list.filter(\.isEmail).count
            LabeledContent("Steps", value: list.isEmpty ? "None" : "\(list.count) (\(emails) email\(emails == 1 ? "" : "s"))")
        }
    }

    @ViewBuilder
    private func socialSection(_ part: CampaignReviewPart<CampaignLaunchSocial>) -> some View {
        Section("Social steps") {
            switch part {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking social accounts").foregroundStyle(WTheme.inkSecondary)
                }
            case let .hidden(why), let .failed(why):
                Text(why).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            case let .loaded(state):
                ForEach(state.channels, id: \.self) { channel in
                    if let ready = state.ready {
                        let count = ready[channel] ?? 0
                        LabeledContent(CampaignSocialNames.label(channel)) {
                            Text(count == 0 ? "No account" : "\(count) account\(count == 1 ? "" : "s")")
                                .foregroundStyle(count == 0 ? WTheme.negative : WTheme.inkSecondary)
                        }
                    } else {
                        LabeledContent(CampaignSocialNames.label(channel), value: "Not checked")
                    }
                }
                if let reason = state.unknownReason {
                    Text(reason).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
                if !state.missing.isEmpty {
                    Text("This campaign has \(CampaignSocialNames.list(state.missing)) steps but no \(CampaignSocialNames.list(state.missing, joiner: "or")) account to run them. Pick one in the campaign's settings or connect one first.")
                        .font(.footnote)
                        .foregroundStyle(WTheme.negative)
                }
                if let missing = loaded?.socialMissingHandleCount, missing > 0 {
                    Text("\(missing == 1 ? "1 contact has" : "\(missing.formatted()) contacts have") no handle on a channel this campaign uses and will skip those steps.")
                        .font(.footnote)
                        .foregroundStyle(WTheme.warning)
                }
            }
        }
    }

    @ViewBuilder
    private var preflightSection: some View {
        Section {
            switch review.preflight {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Running pre-send checks").foregroundStyle(WTheme.inkSecondary)
                }
            case let .hidden(why):
                Text(why).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            case let .failed(message):
                retryRow("Pre-send checks didn't run. \(message) They're advice only; the server checks again when you start.")
            case .loaded:
                if blockingChecks.isEmpty && warningChecks.isEmpty {
                    Label("Pre-send checks passed.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(WTheme.positive)
                }
                ForEach(blockingChecks + warningChecks) { check in
                    checkRow(check)
                }
            }
        } header: {
            Text("Needs attention")
        } footer: {
            if !blockingChecks.isEmpty {
                Text("These checks are advice. The server refuses a start that is missing setup, and says what to fix.")
            }
        }
    }

    private func checkRow(_ check: CampaignPreflightCheck) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(check.message ?? check.key.replacingOccurrences(of: "_", with: " "))
                    .fixedSize(horizontal: false, vertical: true)
                if let fix = check.remediation, !fix.isEmpty {
                    Text(fix).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            }
        } icon: {
            Image(systemName: check.isBlocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(check.isBlocking ? WTheme.negative : WTheme.warning)
        }
        .font(.subheadline)
    }

    private func retryRow(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Retry") { Task { await reload() } }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.borderless)
                .disabled(phase != .idle)
        }
    }

    private func trackingSummary(_ campaign: Campaign) -> String {
        switch (campaign.openTracking ?? true, campaign.linkTracking ?? true) {
        case (true, true): "Opens and links"
        case (true, false): "Opens"
        case (false, true): "Links"
        case (false, false): "Off"
        }
    }

    private func changeSummary(_ campaign: Campaign) -> String {
        var text = (campaign.entryDelayMinutes ?? 0) > 0
            ? "The campaign starts now; each contact's first email goes out once their delay is up, paced to the schedule and your mailbox limits."
            : "Sending begins on the schedule, paced to the daily cap and your mailbox limits."
        text += " The lead count above is a snapshot: each email goes to the leads that are eligible when it sends."
        if campaign.continuous == true {
            text += " Out of leads, it stays active and waits for new ones."
        } else if campaign.status == "completed" {
            text += " If every lead has already finished, it stays active and waits for new ones."
        }
        text += " Pausing stops new sends until you start it again; a minute must pass between status changes."
        return text
    }

    // MARK: Footer and success

    /// Why Start is off right now, or nil when it may be pressed.
    private func blocker(at date: Date) -> String? {
        guard access.start else { return "Your role can't start campaigns." }
        guard let loaded else {
            return review.campaign.isLoading ? "Checking the campaign before it can start." : "Retry above to read the campaign again."
        }
        guard loaded.canStart else {
            return loaded.canPause ? "This campaign is already running." : "This campaign can't be started from its current status."
        }
        guard review.reviewed != nil else {
            if case .failed = review.steps { return "Retry the steps above before starting." }
            return "Finishing the review before it can start."
        }
        if socialBlocked { return "Pick or connect the missing social accounts first." }
        if cooldown(loaded, at: date) > 0 { return "" }
        return nil
    }

    private var footer: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let wait = loaded.map { cooldown($0, at: context.date) } ?? 0
            let reason = blocker(at: context.date)
            VStack(spacing: 8) {
                if activeRisk != nil, phase == .idle, reason == nil {
                    Button("Start anyway…") { confirmRisk = true }
                        .buttonStyle(OutlineButtonStyle(size: .regular, fullWidth: true))
                }
                Button { start(acknowledgeRisk: false) } label: {
                    if phase == .launching {
                        ProgressView().tint(WTheme.inkInverse)
                    } else if wait > 0 {
                        Text("Available in \(wait)s")
                    } else {
                        Label(loaded?.statusBucket == .paused ? "Resume campaign" : "Start campaign", systemImage: "play.fill")
                    }
                }
                .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
                .disabled(phase != .idle || reason != nil)
                if phase == .idle, let reason, !reason.isEmpty {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(WTheme.inkSecondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .background(.bar)
        }
    }

    private func success(waiting: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(WTheme.positive)
                .symbolEffect(.bounce, value: waiting)
            Text(waiting ? "Running, waiting for leads" : "Campaign started")
                .font(.title3.weight(.semibold))
            Text(waiting ? "\(name) sends to leads as they arrive." : "\(name) is now sending on its schedule.")
                .font(.subheadline)
                .foregroundStyle(WTheme.inkSecondary)
                .multilineTextAlignment(.center)
            Button("Done") { close() }
                .buttonStyle(InkButtonStyle(size: .regular))
                .padding(.top, 8)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }

    /// The server waits a minute between status changes.
    private func cooldown(_ campaign: Campaign, at date: Date) -> Int {
        guard let changed = campaign.lastStatusChangeAt else { return 0 }
        return max(0, 60 - Int(date.timeIntervalSince(changed)))
    }

    // MARK: Actions

    /// Reads the review again on the main actor, so nothing bound to this member crosses into a background closure.
    @MainActor private func reload(keepingError: Bool = false) async {
        guard phase != .launching else { return }
        if !keepingError { error = nil }
        await review.load(env.api, request: request, reads: .init(access))
    }

    private func start(acknowledgeRisk: Bool) {
        guard phase == .idle, let reviewed = review.reviewed, blocker(at: .now) == nil else { return }
        if acknowledgeRisk {
            // Only a warning given on this exact review may be acknowledged.
            guard activeRisk != nil else {
                risk = nil
                return
            }
        }
        guard request.allowed(env.session) else {
            error = WorkspaceAsk<Void>.outdated
            return
        }
        let session = env.session
        let request = request
        let attempt = CampaignLaunchAttempt(reviewed: reviewed, acknowledgeRisk: acknowledgeRisk) { request.allowed(session) }
        error = nil
        risk = nil
        phase = .launching
        Task {
            let outcome = await launch(attempt)
            switch outcome {
            case let .started(waiting):
                withAnimation(.snappy) { phase = .done(waiting: waiting) }
                try? await Task.sleep(for: .milliseconds(1400))
                if case .done = phase { dismiss() }
            case let .listRisk(message):
                phase = .idle
                error = message
                if review.reviewed == reviewed { risk = RiskWarning(message: message, reviewed: reviewed) }
            case let .refused(message), let .changed(message), let .unchecked(message), let .unknown(message):
                phase = .idle
                error = message
                await reload(keepingError: true)
            case .outdated:
                phase = .idle
                error = WorkspaceAsk<Void>.outdated
            case .cancelled:
                phase = .idle
            }
        }
    }

    private func close() {
        guard phase != .launching else { return }
        review.cancel()
        dismiss()
    }

    private func leaveIfMoved() {
        guard phase != .launching, !request.ask.current(env.session) else { return }
        review.cancel()
        dismiss()
    }
}

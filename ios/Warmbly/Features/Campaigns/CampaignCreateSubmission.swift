import SwiftUI

/// One create the member confirmed, fixed before it first went out: what was asked, where, by whom, and the exact bytes and key.
private struct CampaignCreateIntent {
    let body: WorkspaceDocument
    let bytes: Data
    let key: String
    /// The lists this request links once it saves; never the ones chosen after it.
    let segments: [String]
    let owner: WorkspaceOwner
    let origin: String
    let identity: Int
    /// Role, scope and permissions when it was confirmed (`SessionStore.shellIdentity`).
    let access: String
    let issuedAt: Date

    var scope: CampaignWriteScope { CampaignWriteScope(owner: owner, identity: identity) }

    /// The server keeps the key 24 hours; past `SendAttempt.keyLifetime`, or with a clock that moved back, it proves nothing.
    var keyLive: Bool {
        let age = Date.now.timeIntervalSince(issuedAt)
        return age >= 0 && age < SendAttempt.keyLifetime
    }
}

/// A campaign the server confirmed, with where it was saved and the lists still owed to it.
private struct CampaignCreateSaved {
    let campaign: Campaign
    let owner: WorkspaceOwner
    let origin: String
    let identity: Int
    let segments: [String]
    var linked: Bool
    /// A setting the server accepted without keeping it.
    var dropped: String?
}

/// Saves one draft under a stable Idempotency-Key, then links the lists that request was made with, like the web wizard.
@MainActor
@Observable
final class CampaignCreateSubmitter {
    enum Intent {
        /// New answers under a new key, only while no earlier save is unresolved.
        case new
        /// The request sent before, byte for byte, under its key, with its own lists.
        case resend
        /// New answers under a new key although an earlier save may have gone through; the member confirmed it.
        case startOver
    }

    /// Where an unanswered save stands.
    enum Pending: Equatable {
        /// No answer arrived; the same request again gets the first one's answer.
        case replayable
        /// The server is still working on it; the same request again shortly tells how it ended.
        case processing
        /// It may have saved and resending can't tell: check Drafts before saving again.
        case unresolved
    }

    enum Result {
        /// Saved, linked and openable here.
        case open(Campaign)
        /// Saved, with something still to show: unlinked lists or a context that moved.
        case saved
        /// Not saved, or not known to be; the issue says which.
        case stopped
        /// A duplicate tap or an answer that arrived after the flow moved on.
        case ignored
    }

    private(set) var busy = false
    private(set) var issue: String?
    private(set) var pending: Pending?
    private(set) var linkIssue: String?
    private(set) var linkRetryable = false
    /// Why a saved draft can't be opened from here.
    private(set) var savedNote: String?

    @ObservationIgnored private var intent: CampaignCreateIntent?
    @ObservationIgnored private var savedState: CampaignCreateSaved?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var run = 0
    /// Mirrors `savedState` for views.
    private(set) var saved: Campaign?

    /// A save went out with no definite answer.
    var uncertain: Bool { pending != nil }

    /// Whether the unanswered request may go again now: replayable, key still live, same member, workspace, server and access.
    func canResend(_ session: SessionStore) -> Bool {
        guard let intent, pending == .replayable || pending == .processing, intent.keyLive else { return false }
        return session.workspaceOwner == intent.owner && APIClient.originKey() == intent.origin
            && session.shellIdentity == intent.access && !session.isSwitchingOrganization
    }

    /// Whether the unanswered request was for other answers or other lists than these.
    func pendingDiffers(from body: WorkspaceDocument, segments: [String]) -> Bool {
        guard let intent else { return false }
        return intent.body != body || Set(intent.segments) != Set(segments)
    }

    /// The saved draft when it belongs to the workspace and server on screen; nil hides it from another one.
    func savedHere(_ session: SessionStore) -> Campaign? {
        guard let state = savedState, session.workspaceOwner == state.owner, APIClient.originKey() == state.origin else { return nil }
        return state.campaign
    }

    /// Drops every attempt and answer; one still on its way is ignored when it lands.
    func reset() {
        generation += 1
        run += 1
        busy = false
        issue = nil
        pending = nil
        linkIssue = nil
        linkRetryable = false
        savedNote = nil
        intent = nil
        savedState = nil
        saved = nil
    }

    func dismissIssue() {
        if pending == nil { issue = nil }
    }

    /// Creates the campaign, then links the lists the request was made with.
    func submit(_ body: WorkspaceDocument, segments: [String], intent mode: Intent,
                env: AppEnvironment, store: CampaignsStore) async -> Result {
        guard !busy, savedState == nil else { return .ignored }
        let session = env.session
        if mode == .new, pending != nil {
            issue = "Your last save may have gone through. Confirm before saving again."
            return .stopped
        }
        if mode == .resend, intent == nil { return .ignored }
        let access = CampaignAccess(session: session)
        guard access.create else {
            issue = "Your access doesn't allow creating campaigns in this workspace."
            return .stopped
        }
        guard let owner = session.workspaceOwner else {
            issue = "No workspace is open."
            return .stopped
        }
        let ask = WorkspaceAsk(owner.orgID, message: "", session: session)
        let origin = APIClient.originKey()
        let gen = generation
        run += 1
        let mine = run
        busy = true
        defer { if run == mine { busy = false } }
        let identity = await env.api.identity
        guard gen == generation else { return .ignored }
        guard ask.current(session), owner == session.workspaceOwner, origin == APIClient.originKey() else {
            issue = WorkspaceAsk<String>.outdated
            return .stopped
        }

        let current: CampaignCreateIntent
        switch mode {
        case .resend:
            guard let earlier = intent else { return .ignored }
            guard pending != .unresolved else {
                issue = Self.checkDrafts
                return .stopped
            }
            guard earlier.owner == owner, earlier.origin == origin, earlier.identity == identity,
                  earlier.access == session.shellIdentity, earlier.keyLive else {
                pending = .unresolved
                issue = "The earlier save was made under another sign-in, workspace, server or access, or too long ago to resend safely. " + Self.checkDrafts
                return .stopped
            }
            current = earlier
        case .new, .startOver:
            guard segments.isEmpty || access.pickSegments else {
                issue = "Linking lists needs access to contacts. Remove the lists or ask an admin."
                return .stopped
            }
            guard let bytes = try? SendAttempt.encode(body) else {
                issue = "The campaign couldn't be prepared, so it wasn't sent."
                return .stopped
            }
            current = CampaignCreateIntent(body: body, bytes: bytes, key: UUID().uuidString, segments: Self.unique(segments),
                                           owner: owner, origin: origin, identity: identity,
                                           access: session.shellIdentity, issuedAt: .now)
            // Fixed before the first send; every retry reuses it until the answer is definite.
            intent = current
            pending = nil
        }
        issue = nil
        let replay = mode == .resend

        let campaign: Campaign
        do {
            campaign = try await store.create(env.api, scope: current.scope, bodyData: current.bytes, idempotencyKey: current.key)
        } catch {
            guard gen == generation else { return .ignored }
            settle(error, replay: replay)
            return .stopped
        }
        guard gen == generation else { return .ignored }
        guard !campaign.id.isEmpty else {
            pending = .unresolved
            issue = "The server's answer didn't identify the campaign. " + Self.checkDrafts
            return .stopped
        }
        intent = nil
        pending = nil
        let state = CampaignCreateSaved(campaign: campaign, owner: current.owner, origin: current.origin,
                                        identity: current.identity, segments: current.segments, linked: current.segments.isEmpty,
                                        dropped: Self.droppedAllocation(asked: current.body, saved: campaign))
        savedState = state
        saved = campaign
        savedNote = state.dropped
        if !state.linked {
            await link(env: env)
            guard gen == generation else { return .ignored }
            if linkIssue != nil { return .saved }
        }
        if let campaign = await openable(env), state.dropped == nil { return .open(campaign) }
        return .saved
    }

    /// What the saved draft is missing: a dropped setting, lists left to link, or both.
    var savedIssue: String? {
        let parts = [savedNote, linkIssue].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// An older server drops the allocation fields without an error.
    private static func droppedAllocation(asked: WorkspaceDocument, saved: Campaign) -> String? {
        guard asked["priority"] != nil else { return nil }
        let kept = saved.allocation?.fields ?? [:]
        return kept.allSatisfy { asked[$0.key] == $0.value } && !kept.isEmpty ? nil
            : "The server did not save this campaign's priority or sender allocation. Try saving again before launching."
    }

    /// Links the lists again after a partial save, in the workspace and under the sign-in it was saved with.
    func retryLink(env: AppEnvironment) async {
        guard !busy, let state = savedState, !state.linked else { return }
        run += 1
        let mine = run
        busy = true
        defer { if run == mine { busy = false } }
        await link(env: env)
    }

    /// The saved campaign, while the member, workspace, server and sign-in it was saved under are still on screen.
    func openable(_ env: AppEnvironment) async -> Campaign? {
        guard let state = savedState else { return nil }
        let gen = generation
        let identity = await env.api.identity
        guard gen == generation, let now = savedState, now.campaign.id == state.campaign.id else { return nil }
        guard identity == state.identity, env.session.workspaceOwner == state.owner, APIClient.originKey() == state.origin else {
            savedNote = "Saved as a draft in the workspace and sign-in you started with. Open it from Drafts there."
            return nil
        }
        savedNote = state.dropped
        return state.campaign
    }

    // MARK: Linking

    /// Whether the saved scope is still the one on screen, with access to link lists; the reason when not.
    private func linkContext(_ state: CampaignCreateSaved, env: AppEnvironment) async -> String? {
        let identity = await env.api.identity
        let access = CampaignAccess(session: env.session)
        guard identity == state.identity, env.session.workspaceOwner == state.owner, APIClient.originKey() == state.origin,
              !env.session.isSwitchingOrganization else {
            return "Saved as a draft. The lists weren't linked because the workspace, server or sign-in changed. Link them from the campaign there."
        }
        guard access.editAudience, access.pickSegments else {
            return "Saved as a draft. The lists weren't linked because your access changed. Link them from the campaign if you still can."
        }
        return nil
    }

    /// Links once with `initial_segment_ids`, which the server applies only to a draft with no lists; checks first, never falls back.
    private func link(env: AppEnvironment) async {
        guard let state = savedState else { return }
        let gen = generation
        linkIssue = nil
        linkRetryable = false
        if let reason = await linkContext(state, env: env) {
            guard gen == generation else { return }
            linkIssue = reason
            return
        }
        guard gen == generation else { return }
        let api = env.api
        let id = state.campaign.id
        let scope = CampaignWriteScope(owner: state.owner, identity: state.identity)
        let expected = Set(state.segments.map { $0.lowercased() })
        var sent = false
        do {
            let fresh: Campaign = try await CampaignLaunchGuard.bound(scope) { try await api.get("campaigns/\(id)") }
            guard gen == generation else { return }
            guard fresh.id == id, let status = fresh.status else {
                fail("Saved as a draft, but its status couldn't be confirmed, so the lists weren't linked.", retry: true)
                return
            }
            guard status == "draft" else {
                fail("Saved, but it's no longer a draft, so the lists weren't linked. " + Self.linkByHand, retry: false)
                return
            }
            let answer: WorkspaceValue = try await CampaignLaunchGuard.bound(scope) { try await api.get("campaigns/\(id)/segments") }
            guard gen == generation else { return }
            guard let linked = Self.linkedSegments(answer) else {
                fail("Saved as a draft, but its linked lists came back in a form Warmbly couldn't read, so nothing was linked.", retry: true)
                return
            }
            if linked == expected {
                finishLink()
                return
            }
            guard linked.isEmpty else {
                fail("Saved as a draft. Other lists are already linked to it, so yours weren't added. " + Self.linkByHand, retry: false)
                return
            }
            if let reason = await linkContext(state, env: env) {
                guard gen == generation else { return }
                fail(reason, retry: false)
                return
            }
            guard gen == generation else { return }
            // Only the guarded field: a server without it refuses for want of segment_ids instead of replacing anything.
            let body: WorkspaceDocument = ["initial_segment_ids": .strings(state.segments)]
            sent = true
            let written: WorkspaceValue = try await CampaignLaunchGuard.bound(scope) {
                try await api.change(.put, "campaigns/\(id)/segments", body)
            }
            guard gen == generation else { return }
            guard Self.linkedSegments(written) == expected else {
                fail("The lists were sent, but the answer didn't confirm them. Try linking again to check the campaign's lists first.", retry: true)
                return
            }
            finishLink()
        } catch let failure as APIError {
            guard gen == generation else { return }
            guard sent, case let .server(status, payload) = failure, status == 400 || status == 409 else {
                linkFailed(failure, sent: sent)
                return
            }
            if status == 409, failure.code == Self.notInitial {
                await settleConflict(api: api, scope: scope, id: id, expected: expected, gen: gen,
                                     message: payload?.message ?? "This campaign's lists changed, so yours weren't linked.")
            } else if status == 400, (payload?.message ?? "").contains("segment_ids is required") {
                fail("Saved as a draft. This server can't link lists safely from the app, so nothing was linked. " + Self.linkByHand, retry: false)
            } else {
                fail("Saved as a draft, but the server refused the lists: " + (payload?.message ?? failure.localizedDescription) + " " + Self.linkByHand, retry: false)
            }
        } catch {
            guard gen == generation else { return }
            linkFailed(error, sent: sent)
        }
    }

    /// After a refusal, the links as they stand: the same lists finish the link, anything else is left to the member.
    private func settleConflict(api: APIClient, scope: CampaignWriteScope, id: String, expected: Set<String>, gen: Int, message: String) async {
        let answer = try? await CampaignLaunchGuard.bound(scope) { () async throws -> WorkspaceValue in
            try await api.get("campaigns/\(id)/segments")
        }
        guard gen == generation else { return }
        if let answer, Self.linkedSegments(answer) == expected {
            finishLink()
            return
        }
        fail("Saved as a draft. " + message + " " + Self.linkByHand, retry: false)
    }

    /// A read that failed changed nothing; a write without an answer is unconfirmed and the retry reads the links first.
    private func linkFailed(_ error: Error, sent: Bool) {
        let transient = CampaignReadFailure.classify(error) == .transient || error is CancellationError
        if sent, transient {
            fail("Saved as a draft, but Warmbly didn't hear whether the lists were linked. Try linking again: it checks the campaign's lists before sending anything.", retry: true)
        } else {
            fail("Saved as a draft, but linking the lists didn't finish. \(error.localizedDescription)", retry: transient)
        }
    }

    private static let notInitial = "campaign_segments_not_initial"
    private static let linkByHand = "Open the campaign, check its Linked segments and link the lists there."

    private func fail(_ message: String, retry: Bool) {
        linkIssue = message
        linkRetryable = retry
    }

    private func finishLink() {
        savedState?.linked = true
        linkIssue = nil
        linkRetryable = false
    }

    /// `{"data": [{"segment_id": …}]}` as the server writes it; nil for any other shape, never an empty list.
    private static func linkedSegments(_ value: WorkspaceValue) -> Set<String>? {
        guard case let .object(root) = value, case let .array(rows)? = root["data"] else { return nil }
        var out = Set<String>()
        for row in rows {
            guard case let .object(link) = row, case let .string(id)? = link["segment_id"], !id.isEmpty,
                  out.insert(id.lowercased()).inserted else { return nil }
        }
        return out
    }

    private static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    // MARK: Outcomes

    private static let checkDrafts = "Check Drafts before saving it again; a new save could leave two campaigns."
    private static let noAnswer = "Warmbly didn't hear back, so the campaign may have been saved. Try again to resend the same request and get the first answer."

    /// Sorts a failure into a certain refusal, an unanswered request that may go again, or one that can't be resolved by resending.
    private func settle(_ error: Error, replay: Bool) {
        switch error {
        case let scope as RequestScopeError:
            switch scope {
            case .workspaceSwitching, .workspaceUnconfirmed, .workspaceUnavailable, .busy:
                refusedBeforeSending(scope.localizedDescription, replay: replay)
            case .signedOut, .serverChanged, .workspaceChanged:
                unresolved(scope.localizedDescription)
            }
        case is CancellationError, is URLError:
            replayable(Self.noAnswer)
        case let failure as APIError:
            switch failure {
            case .network:
                replayable(Self.noAnswer)
            case .decoding:
                unresolved("The server answered in a form Warmbly couldn't read, so the campaign may have been saved.")
            case .unauthorized:
                refusedBeforeSending("Your sign-in expired. Sign in again to continue.", replay: replay)
            case .rateLimited:
                refusedBeforeSending("Too many requests just now. Wait a moment, then try again.", replay: replay)
            case .notConfigured:
                refusedBeforeSending(failure.localizedDescription, replay: replay)
            case let .server(status, payload):
                let message = payload?.message ?? failure.localizedDescription
                if status == 401 || status == 403 || status == 429 {
                    refusedBeforeSending(message, replay: replay)
                } else if status == 408 {
                    replayable(Self.noAnswer)
                } else if status == 409, failure.code == "idempotency_outcome_unknown" {
                    unresolved("The server couldn't tell whether the campaign was saved.")
                } else if status == 409, message.contains("still processing") {
                    pending = .processing
                    issue = "The campaign is still being saved. Wait a moment, then try again to see how it ended."
                } else if status == 409, message.contains("Idempotency-Key") {
                    unresolved("The server matched this save to a different request.")
                } else if status >= 500 || status == 499 {
                    unresolved("The server failed while saving, so the campaign may have been saved.")
                } else if replay {
                    unresolved("The resend was refused (\(message)), which doesn't show whether the first save went through.")
                } else {
                    intent = nil
                    pending = nil
                    issue = message
                }
            }
        default:
            replayable(Self.noAnswer)
        }
    }

    /// Stopped before the server looked at the key: a fresh request saved nothing, a resend leaves the earlier one as it was.
    private func refusedBeforeSending(_ message: String, replay: Bool) {
        if replay {
            issue = message + " Your earlier save may still have gone through."
        } else {
            intent = nil
            pending = nil
            issue = message
        }
    }

    private func replayable(_ message: String) {
        if pending != .unresolved { pending = intent?.keyLive == true ? .replayable : .unresolved }
        issue = pending == .unresolved ? message + " " + Self.checkDrafts : message
    }

    private func unresolved(_ message: String) {
        pending = .unresolved
        issue = message + " " + Self.checkDrafts
    }
}

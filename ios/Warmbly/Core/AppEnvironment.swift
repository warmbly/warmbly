import Foundation
import Observation

/// `GET /v1/unibox/count`: unread Inbox conversations, as the Inbox view lists them.
private struct UniboxUnseenCount: Decodable, Sendable {
    var count: Int?
}

/// Live tab-badge counts. The Inbox one is read from `unibox/count` for the open member and workspace only.
@MainActor
@Observable
final class AppBadges {
    private(set) var uniboxUnread: Int = 0

    @ObservationIgnored private var api: APIClient?
    @ObservationIgnored private weak var session: SessionStore?
    /// Bumped whenever the count may belong to another member, workspace, sign-in or permission set.
    @ObservationIgnored private var uniboxEpoch = 0
    /// The scope the shown count was read for; a different one starts from zero.
    @ObservationIgnored private var uniboxOwner: WorkspaceOwner?
    /// The epoch whose read is running, so a refresh during it folds into one more read instead of a parallel one.
    @ObservationIgnored private var uniboxRunning: Int?
    @ObservationIgnored private var uniboxAgain = false

    fileprivate func bind(api: APIClient, session: SessionStore) {
        self.api = api
        self.session = session
    }

    /// Forgets the Inbox count: sign-out, leaving the workspace or losing inbox access.
    func clearUnibox() {
        uniboxEpoch += 1
        uniboxOwner = nil
        uniboxAgain = false
        uniboxUnread = 0
    }

    /// The open member, workspace or access changed: a different workspace starts at zero, then reads again.
    func uniboxScopeChanged() {
        guard let session, session.phase == .ready, let owner = session.workspaceOwner, session.can(.accessUnibox) else {
            clearUnibox()
            return
        }
        uniboxEpoch += 1
        uniboxAgain = false
        if owner != uniboxOwner {
            uniboxOwner = nil
            uniboxUnread = 0
        }
        refreshUnibox()
    }

    /// Reads the Inbox count again; calls while one read runs collapse into a single follow-up read.
    func refreshUnibox() {
        guard let session, session.phase == .ready, session.workspaceOwner != nil, session.can(.accessUnibox) else {
            if uniboxUnread != 0 || uniboxOwner != nil { clearUnibox() }
            return
        }
        if uniboxRunning == uniboxEpoch {
            uniboxAgain = true
            return
        }
        let epoch = uniboxEpoch
        uniboxRunning = epoch
        Task { await runUnibox(epoch) }
    }

    private func runUnibox(_ epoch: Int) async {
        defer { if uniboxRunning == epoch { uniboxRunning = nil } }
        repeat {
            uniboxAgain = false
            guard await readUnibox(epoch) else { return }
        } while uniboxAgain && epoch == uniboxEpoch
    }

    /// One read, applied only while the member, workspace, sign-in, server and access it was read for still hold.
    private func readUnibox(_ epoch: Int) async -> Bool {
        guard let api, let session, epoch == uniboxEpoch, let owner = session.workspaceOwner, session.can(.accessUnibox) else { return false }
        let identity = await api.identity
        guard epoch == uniboxEpoch, owner == session.workspaceOwner else { return false }
        let scope = UniboxActionScope(owner: owner, identity: identity, origin: APIClient.originKey())
        let read: UniboxUnseenCount
        do {
            read = try await scope.run { try await api.get("unibox/count") }
        } catch let APIError.server(status, _) where status == 403 {
            // Inbox access was taken away: the badge goes rather than freezing on its last value.
            if epoch == uniboxEpoch, owner == session.workspaceOwner { clearUnibox() }
            return false
        } catch {
            // Best effort, like the web badge: a failed read keeps the last count for this scope.
            return epoch == uniboxEpoch
        }
        guard epoch == uniboxEpoch, owner == session.workspaceOwner, scope.origin == APIClient.originKey(),
              session.can(.accessUnibox), await api.identity == identity, epoch == uniboxEpoch else { return false }
        if let count = read.count {
            uniboxOwner = owner
            uniboxUnread = max(0, count)
        }
        return true
    }
}

/// Root object graph, injected once via `.environment(...)`.
@MainActor
@Observable
final class AppEnvironment {
    let api: APIClient
    let session: SessionStore
    let realtime: RealtimeService
    let badges = AppBadges()
    let aiConsent: AIConsent
    /// The workspace the shell last opened, so badges reset only when it changes.
    @ObservationIgnored private var readyOrg: String?

    init() {
        let api = APIClient()
        self.api = api
        session = SessionStore(api: api)
        realtime = RealtimeService(api: api)
        let consent = AIConsent(api: api, session: session)
        aiConsent = consent
        Task { await api.onAIRequest({ try await consent.require() }, allowed: { try await consent.permitsOptional() }) }
        PushManager.shared.configure(api: api)
        badges.bind(api: api, session: session)

        session.onReady = { [weak self] userID, orgID in
            guard let self else { return }
            // Counts belong to the workspace they were read in.
            if readyOrg != orgID { badges.clearUnibox() }
            readyOrg = orgID
            realtime.connect(userID: userID, orgID: orgID)
            // A new or resumed workspace shows its Inbox count without the tab being opened.
            badges.uniboxScopeChanged()
            PushManager.shared.sessionReady()
        }
        session.onWorkspaceLeft = { [weak self] in
            guard let self else { return }
            // Removed from the workspace, or its switch unconfirmed: none of its topics or counts stay.
            readyOrg = nil
            realtime.disconnect()
            badges.clearUnibox()
        }
        session.onSessionRenewed = { [weak self] userID, orgID in
            guard let self else { return }
            // The socket was opened with the retired session; reconnect it with the new one.
            realtime.disconnect()
            if let orgID { realtime.connect(userID: userID, orgID: orgID) }
            // The count was read under the retired session; read it under the new one.
            badges.uniboxScopeChanged()
            PushManager.shared.sessionReady()
        }
        session.beforeSignOut = { identity in
            await PushManager.shared.unregister(identity: identity)
        }
        session.onLoggedOut = { [weak self] in
            self?.readyOrg = nil
            self?.realtime.disconnect()
            self?.badges.clearUnibox()
            // Unsaved compose edits belong to the sign-in that ended; no later one writes them.
            ComposeDraftOutbox.shared.clear()
            // Kept retry bytes, keys and summaries belong to the sign-in that ended.
            SocialRetry.clearAll()
            ConnectorCharge.clearAll()
            AutomationTestCharge.clearAll()
            CampaignAIRun.clearAll()
            CampaignTestSends.clearAll()
            PlacementStarts.clearAll()
            PushManager.shared.sessionEnded()
        }
    }
}

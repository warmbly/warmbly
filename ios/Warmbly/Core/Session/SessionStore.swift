import Foundation
import Observation

enum SessionPhase: Equatable {
    case launching
    case loggedOut
    /// A stored session exists but the backend can't be reached: keep the
    /// login and retry instead of bouncing the user to sign-in.
    case unreachable
    case onboarding
    case selectOrg
    case ready
}

enum LoginOutcome {
    case loggedIn
    case needsTwoFA(pendingToken: String)
    /// A code was emailed and must be confirmed with `confirmLogin`. Not every
    /// deployment sends one: self-hosted installs default to signing in without
    /// it, so a login can resolve on the first call.
    case needsCode(session: String)
    /// The password was an issued initial one; `chooseInitialPassword` replaces it and continues.
    case needsNewPassword(pendingToken: String)
}

/// What an emailed sign-in code led to.
enum EmailSignInOutcome {
    case loggedIn
    case needsTwoFA(pendingToken: String)
    /// The account was created, but its first session could not be opened.
    case createdSignedOut
}

/// What a password sign-up led to.
enum SignUpOutcome {
    case loggedIn
    case needsCode(session: String)
    /// The account exists and still has to sign in.
    case created
}

/// A federated sign-in on an address that already has a password: nothing is
/// linked until that password reaches `confirmSSOLink`.
struct SSOLinkChallenge: Equatable, Sendable {
    var pendingToken: String
    var email: String
    var provider: String
}

enum SocialOutcome {
    case loggedIn
    case needsTwoFA(pendingToken: String)
    case needsLink(SSOLinkChallenge)
}

/// Owns the auth lifecycle and the active-organization context.
///
/// The active org is server-side session state (`sessions.current_organization_id`),
/// so this store re-POSTs `/organization/switch/:id` once per launch before
/// entering `.ready`, mirroring the web's OrgGate.
@MainActor
@Observable
final class SessionStore {
    let api: APIClient
    private let appAttest: AppAttestClient

    private(set) var phase: SessionPhase = .launching
    /// True when the last sign-out was forced by an expired/revoked session
    /// (not a manual logout); the auth screen shows a notice explaining it.
    private(set) var wasSignedOutBySession = false
    /// The signed-in account as `auth/me` last described it; its label lists are never read from here.
    private var account: User?
    /// The open workspace's folders, tags and categories, read for that workspace and this member's scope.
    private var groups: ScopedGroups?
    /// Bumped whenever the scoped lists may no longer match the open workspace or grants, so an older read never lands.
    private var groupsGeneration = 0
    private(set) var memberships: [OrganizationMember] = []
    private(set) var currentOrgID: String?
    private(set) var currentOrg: OrganizationCurrent?
    private(set) var permissions: OrgPermissions = []
    private(set) var role: String?
    /// View as client: a display-only narrowing of what this member sees in one agency client workspace. Never a grant.
    private(set) var clientPreview: ClientPreview?
    /// Bumped when a sign-in ends or its session is replaced, so a client view and its caches never outlive the sign-in they began in.
    private(set) var clientPreviewSignIn = 0
    /// Numbers each client view, so a late answer for an earlier one cannot change or end a newer one.
    private var clientPreviewSerial = 0

    var onReady: ((_ userID: String, _ orgID: String) -> Void)?
    var onLoggedOut: (() -> Void)?
    /// The member lost the open workspace (removed, or the switch could not be confirmed): leave its topics and badges.
    var onWorkspaceLeft: (() -> Void)?
    /// The session token was replaced for the same account, as after a password change: reconnect what holds it.
    var onSessionRenewed: ((_ userID: String, _ orgID: String?) -> Void)?
    /// Runs at a deliberate sign-out while the sign-in (`identity`) still holds, to undo what this device registered for it.
    var beforeSignOut: ((_ identity: Int) async -> Void)?

    /// Something the next screen should say about the session or workspace, such as a switch that didn't finish.
    var sessionNotice: String?
    /// Set while a switch runs; a second one waits its turn by being refused.
    private(set) var isSwitchingOrganization = false
    /// Which switch owns `isSwitchingOrganization`; a sign-out moves it on, so a stale switch changes nothing.
    private var switchGeneration = 0
    /// Bumped whenever the open workspace or its membership is replaced, so a late refresh never lands on the next one.
    private var openGeneration = 0
    /// Bumped when the open workspace's loaded content must be rebuilt although its id stayed the same.
    private var shellRevision = 0
    /// A restricted member's grants may have changed; the shell rebuilds once nothing is being edited.
    private(set) var accessReloadPending = false
    /// The server (and sign-in state) each multi-step sign-in secret came from; it is only ever sent back there.
    private var flowOrigins: [String: FlowTag] = [:]
    /// Only the latest read of each kind may land, so an older answer never replaces a newer one.
    private var membershipRead = 0
    private var orgRead = 0
    private var userRead = 0
    /// Bumped by each launch attempt and by every completed sign-in, so a late launch changes nothing.
    private var launchGeneration = 0

    /// Where a sign-in flow began: the server it talks to, and the client identity then.
    struct FlowTag: Equatable, Sendable {
        var origin: String
        var identity: Int
    }
    /// The server and address each password sign-in secret belongs to; only those code steps may remember the device.
    private var passwordSignIns: [String: PasswordSignIn] = [:]
    /// A remember token issued at the code step, keyed by the 2FA challenge it waits behind.
    private var pendingTrust: [String: PendingTrust] = [:]
    /// The address a reset was last asked for on each server, so a completed reset forgets only that address's remembered device.
    private var resetAddresses: [String: String] = [:]

    private struct PasswordSignIn {
        var origin: String
        var email: String
    }

    private struct PendingTrust {
        var origin: String
        var email: String
        var token: String
    }

    init(api: APIClient) {
        self.api = api
        self.appAttest = AppAttestClient(api: api)
        // The outer task is one-shot registration (strong self is fine); the
        // stored handler captures weakly to avoid an APIClient<->store cycle.
        Task { [api, self] in
            await api.onAuthFailure { [weak self] identity in
                guard let self else { return }
                Task { @MainActor in self.handleAuthFailure(replacedBy: identity) }
            }
        }
    }

    /// Label lists `auth/me` returned for one workspace, under the member's scope there.
    private struct ScopedGroups {
        var owner: WorkspaceOwner
        var tags: [UserGroup]?
        var categories: [UserGroup]?
        var folders: [UserGroup]?

        init(owner: WorkspaceOwner, from user: User) {
            self.owner = owner
            tags = user.tags
            categories = user.categories
            folders = user.folders
        }
    }

    /// The account, carrying the open workspace's label lists only once they were read for it; nil lists until then.
    var user: User? {
        guard var shown = account else { return nil }
        let scoped = groups.flatMap { $0.owner == workspaceOwner ? $0 : nil }
        shown.tags = scoped?.tags
        shown.categories = scoped?.categories
        shown.folders = scoped?.folders
        return shown
    }

    /// Whether the open workspace's label lists are loaded; false while they are unknown, as after a failed read.
    var workspaceGroupsLoaded: Bool {
        guard let groups, let owner = workspaceOwner else { return false }
        return groups.owner == owner
    }

    /// Whether this member owns the open workspace, from the membership list so a live transfer applies at once; ignores client views.
    var isActualOwner: Bool {
        guard let user, let currentOrgID else { return false }
        if let owner = membership?.organization?.ownerUserID, !owner.isEmpty { return owner == user.id }
        guard let currentOrg, currentOrg.id == currentOrgID else { return false }
        return currentOrg.ownerUserID == user.id
    }

    /// Ownership as screens show it: a client view of a non-owner role hides owner-only screens; previewing Owner never adds them.
    var isOwner: Bool {
        guard isActualOwner else { return false }
        guard let preview = clientPreviewGate else { return true }
        return preview.roleID == ClientPreview.ownerRole
    }

    private var membership: OrganizationMember? {
        memberships.first { $0.organizationID == currentOrgID }
    }

    /// Changes only when what the member may see or do here changes, so the shell rebuilds gated screens without resetting.
    var shellIdentity: String {
        // Built in typed steps: one literal over these optionals is too slow for the type checker.
        let scopeActions: UInt16 = membership?.scopeActions ?? 0
        var previewPart: String = ""
        if let preview: ClientPreview = clientPreviewGate {
            previewPart = "preview:" + preview.roleID + ":" + String(preview.permissions.rawValue)
        }
        var parts: [String] = []
        parts.append(account?.id ?? "")
        parts.append(currentOrgID ?? "")
        parts.append(isOwner ? "owner" : "member")
        parts.append(restricted ? "restricted" : "full")
        parts.append(String(permissions.rawValue))
        parts.append(String(scopeActions))
        parts.append(role ?? "")
        parts.append(String(shellRevision))
        parts.append(previewPart)
        return parts.joined(separator: "|")
    }

    var restricted: Bool { !isActualOwner && membership?.accessScope == "restricted" }

    /// The member and workspace on screen, for binding a long-running flow's calls (`WorkspaceContext.owner`); nil while none is open.
    var workspaceOwner: WorkspaceOwner? {
        guard phase == .ready, let userID = account?.id, let currentOrgID else { return nil }
        return WorkspaceOwner(userID: userID, orgID: currentOrgID)
    }

    /// The agency the current workspace is a client of, if any.
    var currentAgency: OrganizationMember.AgencyRef? { membership?.agency }

    /// Read gate for `permission`; a restricted member reads only their roles' scope reads, inside their grants.
    func can(_ permission: OrgPermissions) -> Bool {
        guard clientPreviewAllows(permission) else { return false }
        if isActualOwner { return true }
        if restricted {
            return !permission.isEmpty && permissions.intersection(.scopeReads).union(scopeActionSet).isSuperset(of: permission)
        }
        return permissions.contains(permission)
    }

    /// Action gate mirroring `ResourceScope.CanAct`; a reseller-paused workspace (`PartnerReadOnlyGate`) takes no writes.
    func canAct(_ permission: OrgPermissions) -> Bool {
        guard !permission.isEmpty, workspaceWritable, clientPreviewAllows(permission) else { return false }
        if isActualOwner { return true }
        if restricted { return scopeActionSet.isSuperset(of: permission) }
        return permissions.contains(permission)
    }

    /// The reseller that manages the open workspace, from that workspace's own `organization/current`; nil when it has none or it is unread.
    var partnerManaged: PartnerManaged? {
        guard phase == .ready, let currentOrg, currentOrg.id == currentOrgID else { return nil }
        return currentOrg.partner
    }

    /// False only while the confirmed open workspace is paused by its reseller; an unread state stays writable and the server decides.
    var workspaceWritable: Bool { partnerManaged?.paused != true }

    /// `billing_enabled` as one server's `auth/config` last answered it.
    struct ServerBillingReading: Equatable {
        let origin: String
        /// Nil from a server too old to send the field.
        let enabled: Bool?
        let links: LegalLinks
        let readAt: Date
    }

    /// The privacy, terms and support links this server publishes.
    struct LegalLinks: Equatable {
        var terms: URL?
        var privacy: URL?
        var support: URL?

        /// Warmbly's own, which only Warmbly Cloud stands behind.
        static let cloud = LegalLinks(terms: URL(string: "https://warmbly.com/terms"), privacy: URL(string: "https://warmbly.com/privacy"),
                                      support: URL(string: "mailto:team@warmbly.com"))
    }

    var legalLinks: LegalLinks {
        let origin = APIClient.originKey()
        if let serverBilling, serverBilling.origin == origin { return serverBilling.links }
        return origin == AppConfig.cloudOrigin.lowercased() ? .cloud : LegalLinks()
    }

    private struct BillingConfigBody: Decodable {
        struct Brand: Decodable {
            let termsURL: String?
            let privacyURL: String?
            let supportEmail: String?
            enum CodingKeys: String, CodingKey {
                case termsURL = "terms_url"
                case privacyURL = "privacy_url"
                case supportEmail = "support_email"
            }
        }

        let billingEnabled: Bool?
        let brand: Brand?
        enum CodingKeys: String, CodingKey {
            case billingEnabled = "billing_enabled"
            case brand
        }

        var links: LegalLinks {
            var support = URLComponents()
            support.scheme = "mailto"
            support.path = brand?.supportEmail?.trimmingCharacters(in: .whitespaces) ?? ""
            return LegalLinks(terms: SessionStore.httpsURL(brand?.termsURL), privacy: SessionStore.httpsURL(brand?.privacyURL),
                              support: support.path.contains("@") ? support.url : nil)
        }
    }

    private(set) var serverBilling: ServerBillingReading?
    /// Bumped at sign-out so a read begun before it lands nowhere.
    private var serverBillingGeneration = 0
    /// The read running for one server; a second caller waits for it instead of asking again.
    private var serverBillingRead: (origin: String, task: Task<Void, Never>)?

    /// False only when this server explicitly said `billing_enabled: false`; nil while unread, failed or not sent.
    var billingEnabled: Bool? {
        guard let serverBilling, serverBilling.origin == APIClient.originKey() else { return nil }
        return serverBilling.enabled
    }

    /// AI use is metered exactly when billing is on (`CreditService.Unmetered` is `BILLING_PROVIDER=none`); nil is unknown.
    var aiMetered: Bool? { billingEnabled }

    /// Reads `billing_enabled` at most every 5 min unless `force`d; on failure an answer under 30 min old stays, never reading as off.
    func refreshServerBilling(force: Bool = false) async {
        let origin = APIClient.originKey()
        if let running = serverBillingRead, running.origin == origin {
            await running.task.value
            return
        }
        if !force, let last = serverBilling, last.origin == origin, Date().timeIntervalSince(last.readAt) < 300 { return }
        let task = Task { await self.readServerBilling(origin) }
        serverBillingRead = (origin, task)
        await task.value
        if serverBillingRead?.task == task { serverBillingRead = nil }
    }

    private func readServerBilling(_ origin: String) async {
        let generation = serverBillingGeneration
        let body: BillingConfigBody? = try? await WorkspaceContext.$origin.withValue(origin) {
            try await api.get("auth/config", authorized: false)
        }
        guard generation == serverBillingGeneration, origin == APIClient.originKey() else { return }
        if let body {
            serverBilling = ServerBillingReading(origin: origin, enabled: body.billingEnabled, links: body.links, readAt: Date())
        } else if let last = serverBilling, last.origin != origin || Date().timeIntervalSince(last.readAt) > 1800 {
            serverBilling = nil
        }
    }

    /// A write in `orgID` was refused because its reseller paused it: the newer answer wins over a cached `active`, then it is read again.
    func notePartnerRefusal(_ code: String?, in orgID: String?) {
        guard code == "organization_suspended" || code == "organization_cancelled",
              phase == .ready, let orgID, orgID == currentOrgID else { return }
        if var org = currentOrg, org.id == orgID, var partner = org.partner, !partner.paused {
            partner.state = code == "organization_cancelled" ? "cancelled" : "suspended"
            org.partner = partner
            currentOrg = org
        }
        Task { await refreshCurrentOrg() }
    }

    private var scopeActionSet: OrgPermissions {
        OrgPermissions(rawValue: membership?.scopeActions ?? 0)
            .intersection(.scopeActions)
            .intersection(permissions)
    }

    /// Whether the product tour is on screen; only ever opened by the member, from Home before the first mailbox or Workspace tools.
    var productTourOpen = false

    /// Closes the tour and records it as seen.
    func finishProductTour() async {
        productTourOpen = false
        guard account?.productTourPending == true else { return }
        _ = try? await api.change(.put, "auth/me/product-tour")
        await refreshUser()
    }

    /// Reloads the caller's memberships so a role, scope or grant change applies without signing out.
    func refreshMembership() async {
        guard phase == .ready, !isSwitchingOrganization, let orgID = currentOrgID, let userID = account?.id else { return }
        let generation = openGeneration
        membershipRead += 1
        let read = membershipRead
        let identity = await api.identity
        // A label read started before this change may carry the old scope; it no longer lands.
        invalidateGroups(hide: false)
        guard let orgs: ListResponse<OrganizationMember> = try? await api.get("organization") else { return }
        let now = await api.identity
        // A switch, sign-out, other account or newer read since the request started owns the state now; checked after the last hop.
        guard read == membershipRead, phase == .ready, !isSwitchingOrganization, generation == openGeneration, orgID == currentOrgID,
              userID == account?.id, identity == now else { return }
        let ownerBefore = membership?.organization?.ownerUserID ?? currentOrg?.ownerUserID
        let scopeBefore = shellIdentity
        memberships = orgs.data.filter { $0.organization != nil }
        if let membership = memberships.first(where: { $0.organizationID == orgID }) {
            permissions = membership.orgPermissions
            role = membership.role
            reconcileClientPreview()
            // Lists read under another role or scope are hidden until they are read again under this one.
            invalidateGroups(hide: shellIdentity != scopeBefore)
            // Ownership moved: the workspace metadata the shell shows is reloaded too.
            if membership.organization?.ownerUserID != ownerBefore { await refreshCurrentOrg() }
            // Grants a restricted member holds are not on the list, so the scoped lists are read again on every change.
            await refreshUser()
        } else {
            leaveWorkspace(notice: "You no longer have access to that workspace.")
            await api.closeWorkspace(WorkspaceOwner(userID: userID, orgID: orgID))
        }
    }

    /// The open workspace is gone for this member: nothing of it stays on screen or subscribed.
    private func leaveWorkspace(notice: String?) {
        openGeneration += 1
        clientPreview = nil
        invalidateGroups(hide: true)
        accessReloadPending = false
        permissions = []
        role = nil
        currentOrg = nil
        currentOrgID = nil
        if let notice { sessionNotice = notice }
        phase = .selectOrg
        onWorkspaceLeft?()
    }

    /// A team change rebuilds a restricted member's shell (their grants aren't listed); deferred while `hold`, via `applyAccessReload`.
    func noteAccessMayHaveChanged(hold: Bool) {
        guard phase == .ready, restricted else { return }
        accessReloadPending = true
        // Grants may have narrowed: the lists read under the old ones leave the screen and are read again.
        invalidateGroups(hide: true)
        Task { await refreshUser() }
        if !hold { applyAccessReload() }
    }

    func applyAccessReload() {
        guard accessReloadPending else { return }
        accessReloadPending = false
        guard phase == .ready, restricted else { return }
        shellRevision += 1
    }

    // MARK: - Client view

    /// The client view in force for this account, server and workspace while still a client of its agency; kept through a switch.
    var activeClientPreview: ClientPreview? {
        guard let preview = clientPreview, phase == .ready, preview.signIn == clientPreviewSignIn,
              preview.userID == account?.id, preview.orgID == currentOrgID, preview.origin == APIClient.originKey(),
              currentAgency?.id == preview.agencyID else { return nil }
        return preview
    }

    /// The view in force, or a pending view for another workspace that allows nothing, so access never widens mid-switch.
    private var clientPreviewGate: ClientPreview? {
        if let preview = activeClientPreview { return preview }
        guard isSwitchingOrganization, let preview = clientPreview, preview.pending, phase == .ready,
              preview.signIn == clientPreviewSignIn, preview.userID == account?.id,
              preview.origin == APIClient.originKey() else { return nil }
        return preview
    }

    /// The permission bits screens are drawn with: the member's own, narrowed by a client view.
    var effectivePermissions: OrgPermissions {
        guard let preview = clientPreviewGate, preview.roleID != ClientPreview.ownerRole else { return permissions }
        return permissions.intersection(preview.permissions)
    }

    /// A client view only takes away. Owner leaves the member's own access as it is; a role keeps only bits it holds.
    private func clientPreviewAllows(_ permission: OrgPermissions) -> Bool {
        guard let preview = clientPreviewGate, preview.roleID != ClientPreview.ownerRole else { return true }
        return preview.permissions.isSuperset(of: permission)
    }

    /// Starts a client view for `orgID` before switching to it and returns its serial. It shows nothing until a role is chosen there.
    @discardableResult
    func beginClientPreview(orgID: String, agencyID: String, returnTo: ClientPreview.Return) -> Int? {
        guard let userID = account?.id, !orgID.isEmpty, !agencyID.isEmpty else { return nil }
        clientPreviewSerial += 1
        clientPreview = ClientPreview(userID: userID, orgID: orgID, origin: APIClient.originKey(), agencyID: agencyID,
                                      roleID: "", roleName: "", permissions: [], returnTo: returnTo,
                                      serial: clientPreviewSerial, signIn: clientPreviewSignIn)
        return clientPreviewSerial
    }

    /// Whether the view numbered `serial` is still the one held for this sign-in, so a late callback can tell it was replaced.
    func holdsClientPreview(_ serial: Int) -> Bool {
        guard let preview = clientPreview else { return false }
        return preview.serial == serial && preview.signIn == clientPreviewSignIn && preview.userID == account?.id
    }

    /// Draws view `serial` as `roleID`; a role the member does not hold is never added (`effectivePermissions` intersects).
    func setClientPreviewRole(serial: Int, roleID: String, roleName: String, permissions rolePermissions: OrgPermissions) {
        guard holdsClientPreview(serial), var preview = clientPreview, !roleID.isEmpty else { return }
        preview.roleID = roleID
        preview.roleName = roleName
        preview.permissions = roleID == ClientPreview.ownerRole ? .owner : rolePermissions
        clientPreview = preview
    }

    /// The client's public brand for view `serial`, read in that workspace.
    func setClientPreviewBrand(serial: Int, brand: ClientPreview.Brand?) {
        guard holdsClientPreview(serial), var preview = clientPreview else { return }
        preview.brand = brand
        clientPreview = preview
    }

    /// Back to the member's real access, for view `serial` only, or whichever is held when nil. No request is made.
    func endClientPreview(serial: Int? = nil, notice: String? = nil) {
        guard let preview = clientPreview else { return }
        if let serial, preview.serial != serial { return }
        clientPreview = nil
        if let notice { sessionNotice = notice }
    }

    /// The sign-in ended or its session was replaced: no client view, or anything bound to one, carries over.
    private func dropClientPreviewForSignIn() {
        clientPreview = nil
        clientPreviewSignIn += 1
    }

    /// A client view whose workspace left its agency, or that belongs to another sign-in or server, ends.
    private func reconcileClientPreview() {
        guard let preview = clientPreview else { return }
        let ours = preview.userID == account?.id && preview.origin == APIClient.originKey()
        let lost = preview.orgID == currentOrgID && currentAgency?.id != preview.agencyID
        if !ours || lost {
            clientPreview = nil
            if ours { sessionNotice = "Client view ended because this workspace is no longer a client of that agency. You see your own access again." }
        }
    }

    /// Leaving an agency is checked again when it runs (after any reauth): the same workspace and agency, and the real owner.
    func confirmAgencyLeave(orgID: String?, agencyID: String) throws {
        guard phase == .ready, let orgID, orgID == currentOrgID, currentAgency?.id == agencyID else {
            throw WorkspaceIssue("The workspace or its agency changed. Nothing was changed; open it again to try.")
        }
        guard isActualOwner else { throw WorkspaceIssue("Only the workspace\u{2019}s owner can take it out of its agency.") }
        guard activeClientPreview == nil else { throw WorkspaceIssue("Exit the client view before leaving the agency.") }
    }

    // MARK: - Launch

    func bootstrap() async {
        #if DEBUG
        // Scripted runs can open a signed-out or first-run screen; the stored session is left alone.
        switch ProcessInfo.processInfo.environment["WARMBLY_DEBUG_PHASE"] {
        case "launching":
            return
        case "signedout":
            phase = .loggedOut
            return
        case "onboarding":
            try? await loadIdentity()
            phase = .onboarding
            return
        case "workspace":
            try? await loadIdentity()
            memberships = []
            phase = .selectOrg
            return
        default:
            break
        }
        #endif
        // Only from the launch screen or the retry screen; a repeated "Try again" supersedes the last attempt.
        guard phase == .launching || phase == .unreachable else { return }
        launchGeneration += 1
        let launch = launchGeneration
        let identity = await api.identity
        guard await api.hasToken else {
            if launch == launchGeneration, phase == .launching || phase == .unreachable { phase = .loggedOut }
            return
        }
        do {
            let fresh: User = try await api.get("auth/me")
            let orgs: ListResponse<OrganizationMember> = try await api.get("organization")
            let now = await api.identity
            // A newer attempt, a sign-out or another sign-in since owns the screen; checked after the last hop.
            guard launch == launchGeneration, identity == now, phase == .launching || phase == .unreachable else { return }
            account = fresh
            memberships = orgs.data.filter { $0.organization != nil }
            await enterApp()
        } catch let error as APIError {
            if case .unauthorized = error {
                let now = await api.identity
                let signedIn = await api.hasToken
                // A sign-in that replaced this one meanwhile is left alone.
                guard launch == launchGeneration, identity == now || !signedIn else { return }
                // The token really is dead; only then drop to sign-in. The
                // user believed they were signed in, so say why they aren't.
                wasSignedOutBySession = true
                if phase != .loggedOut { await clearSession() }
            } else {
                await markUnreachable(launch: launch, identity: identity)
            }
        } catch {
            await markUnreachable(launch: launch, identity: identity)
        }
    }

    /// The retry screen opens only for the launch still running, under the sign-in it began with.
    private func markUnreachable(launch: Int, identity: Int) async {
        let now = await api.identity
        guard launch == launchGeneration, identity == now, phase == .launching || phase == .unreachable else { return }
        phase = .unreachable
    }

    /// Reads the account and memberships for `identity`'s sign-in; label lists are dropped since their workspace is unconfirmed.
    private func loadIdentity() async throws {
        let expected = await api.identity
        let fresh: User = try await api.get("auth/me")
        let orgs: ListResponse<OrganizationMember> = try await api.get("organization")
        guard expected == (await api.identity) else { throw RequestScopeError.signedOut }
        account = fresh
        memberships = orgs.data.filter { $0.organization != nil }
    }

    /// Reloads `/auth/me` for this account; label lists apply only if workspace, grants and role are unchanged. Failures keep state.
    func refreshUser() async {
        guard let userID = account?.id else { return }
        userRead += 1
        let read = userRead
        let identity = await api.identity
        let owner = workspaceOwner
        let generation = groupsGeneration
        // Bound to the workspace on screen, never to the workspace of whichever action called it.
        let fresh: User? = try? await WorkspaceContext.$owner.withValue(owner) { try await api.get("auth/me") }
        let now = await api.identity
        guard let fresh, read == userRead, fresh.id == userID, account?.id == userID, identity == now else { return }
        account = fresh
        if let owner, owner == workspaceOwner, generation == groupsGeneration {
            groups = ScopedGroups(owner: owner, from: fresh)
        }
    }

    /// Drops older label-list reads after a scope change; `hide` also clears the current ones until a new read lands.
    private func invalidateGroups(hide: Bool) {
        groupsGeneration += 1
        if hide { groups = nil }
    }

    /// Reloads `/organization/current` (limits, counts, presence flags) for the workspace still open.
    func refreshCurrentOrg() async {
        guard phase == .ready, let orgID = currentOrgID else { return }
        let generation = openGeneration
        orgRead += 1
        let read = orgRead
        let identity = await api.identity
        guard let fresh: OrganizationCurrent = try? await api.get("organization/current") else { return }
        let now = await api.identity
        guard read == orgRead, phase == .ready, fresh.id == orgID, orgID == currentOrgID, generation == openGeneration,
              identity == now else { return }
        currentOrg = fresh
    }

    /// Post-identity routing: the onboarding questionnaire gates the app
    /// (mirrors the web's /onboarding redirect), then org resolution.
    private func enterApp() async {
        guard let account else { return }
        if account.onboardingCompletedAt == nil {
            phase = .onboarding
            return
        }
        await resolveOrganization()
    }

    /// The answers every server release accepts.
    private static let originalReferralSources: Set<String> = ["google", "x", "reddit", "facebook", "other"]

    /// Submits the onboarding questionnaire, then continues into the app.
    func completeOnboarding(firstName: String, lastName: String, referralSource: String, role: String?, teamSize: String?, workspaceName: String? = nil) async throws {
        let identity = await api.identity
        let userID = account?.id
        var body: [String: String] = [
            "first_name": firstName,
            "last_name": lastName,
            "referral_source": referralSource,
        ]
        if let role { body["role"] = role }
        if let teamSize { body["team_size"] = teamSize }
        do {
            let _: EmptyBody = try await api.patch("auth/me/onboarding", body: body)
        } catch let APIError.server(status, payload)
            where status == 400 && payload?.code != "invalid_name" && !Self.originalReferralSources.contains(referralSource) {
            // A server from before the newer answers refuses them; that must not keep anyone out.
            body["referral_source"] = "other"
            let _: EmptyBody = try await api.patch("auth/me/onboarding", body: body)
        }
        await refreshUser()
        await resolveOrganization()
        // Another account may have signed in while these ran; its workspace is not the one named here.
        guard await api.identity == identity, account?.id == userID else { return }
        await finishOwnWorkspace(name: workspaceName)
    }

    /// Names the workspace made at sign-up and starts it in this device's time zone. Best effort: Settings can change both later.
    private func finishOwnWorkspace(name: String?) async {
        guard let name, !name.isEmpty, phase == .ready, let owner = workspaceOwner, role == "owner", let org = currentOrg else { return }
        var patch: [String: String] = [:]
        if org.name != name { patch["name"] = name }
        if (org.timezone ?? "").isEmpty { patch["timezone"] = TimeZone.current.identifier }
        guard !patch.isEmpty else { return }
        let body = patch
        do {
            try await WorkspaceContext.$owner.withValue(owner) { let _: EmptyBody = try await api.patch("organization/current", body: body) }
        } catch {
            if workspaceOwner == owner, body["name"] != nil { sessionNotice = "Your workspace name wasn't saved. \(error.localizedDescription)" }
            return
        }
        guard workspaceOwner == owner else { return }
        await refreshCurrentOrg()
        await refreshMembership()
    }

    private func resolveOrganization() async {
        guard let userID = account?.id else { return }
        let identity = await api.identity
        let persisted = AppConfig.lastOrganizationID
        let candidate = memberships.first { $0.organizationID == persisted }
            ?? (memberships.count == 1 ? memberships.first : nil)
        if let candidate {
            do {
                try await selectOrganization(candidate.organizationID)
                return
            } catch {
                // fall through to the picker
            }
        }
        // A sign-out or another sign-in since owns the screen now.
        let now = await api.identity
        guard identity == now, account?.id == userID, phase != .loggedOut, phase != .ready else { return }
        // Zero orgs -> create screen; several -> picker. Both render as .selectOrg.
        phase = .selectOrg
    }

    // MARK: - Org switching

    /// Moves the session to `orgID` behind the switch fence (reads wait, changes refused); one at a time, finishing even if cancelled.
    func selectOrganization(_ orgID: String) async throws {
        guard !isSwitchingOrganization else { throw RequestScopeError.busy }
        guard let userID = account?.id else { throw RequestScopeError.signedOut }
        isSwitchingOrganization = true
        switchGeneration += 1
        let generation = switchGeneration
        defer { if switchGeneration == generation { isSwitchingOrganization = false } }
        // Not a child of the caller, and not bound to any action's workspace; at top priority so its adoption is not overtaken by the next screen's reads.
        let run = Task(priority: .high) {
            try await WorkspaceContext.$owner.withValue(nil) {
                try await self.performSwitch(to: orgID, userID: userID, generation: generation)
            }
        }
        try await run.value
    }

    private func performSwitch(to orgID: String, userID: String, generation: Int) async throws {
        let identity = await api.identity
        let previous = phase == .ready ? currentOrgID : nil
        guard generation == switchGeneration, account?.id == userID else { throw RequestScopeError.signedOut }
        let ticket = try await api.beginWorkspaceSwitch()
        /// Whether this switch still owns the session: no sign-out, other account or newer switch since it began.
        func live() async -> Bool {
            let current = await api.identity
            return generation == switchGeneration && account?.id == userID && identity == current
        }
        func throughFence<T>(_ call: () async throws -> T) async throws -> T {
            try await WorkspaceContext.$switchTicket.withValue(ticket) { try await call() }
        }
        func abandon() async throws -> Never {
            await api.commitWorkspaceSwitch(ticket, to: nil)
            await api.endWorkspaceSwitch(ticket)
            throw RequestScopeError.signedOut
        }
        guard await live() else { try await abandon() }

        do {
            let _: SwitchOrgResponse = try await throughFence { try await api.post("organization/switch/\(orgID)") }
        } catch {
            if Self.switchOutcomeUnknown(error), await live() {
                await recoverUnconfirmedWorkspace(returningTo: previous, userID: userID, generation: generation, identity: identity, ticket: ticket)
            }
            // A clear refusal left the session where it was, so the open workspace carries on.
            await api.endWorkspaceSwitch(ticket)
            guard await live() else { throw RequestScopeError.signedOut }
            throw error
        }
        guard await live() else { try await abandon() }

        // Roles, grants and ownership may have changed since launch, so the list is read again before anything is shown.
        var fresh: [OrganizationMember]?
        for _ in 0 ..< 2 where fresh == nil {
            let list: ListResponse<OrganizationMember>? = try? await throughFence { try await api.get("organization") }
            guard await live() else { try await abandon() }
            fresh = list?.data.filter { $0.organization != nil }
        }
        var current: OrganizationCurrent?
        if fresh != nil { current = try? await throughFence { try await api.get("organization/current") } }
        // Label lists are scoped to the session's workspace and this member's grants there, so they are read inside the fence too.
        var profile: User?
        if fresh != nil { profile = try? await throughFence { try await api.get("auth/me") } }
        // Reads made for the old screen are discarded from here, and nothing is open until the new one is on screen.
        await api.commitWorkspaceSwitch(ticket, to: nil)
        guard await live() else { try await abandon() }
        guard let fresh else {
            // The session moved but this member's access there is unknown, so no cached role or permission is used.
            let name = memberships.first { $0.organizationID == orgID }?.organization?.name ?? "that workspace"
            leaveWorkspace(notice: "Warmbly couldn't load your access to \(name). Choose it again to retry.")
            await api.endWorkspaceSwitch(ticket)
            throw RequestScopeError.workspaceUnconfirmed
        }
        memberships = fresh
        guard let membership = fresh.first(where: { $0.organizationID == orgID }) else {
            // The session moved, but this account is not (or no longer) a member there.
            leaveWorkspace(notice: "You're no longer a member of that workspace.")
            await api.endWorkspaceSwitch(ticket)
            throw RequestScopeError.workspaceUnavailable
        }

        // Installed in one main-actor turn, then adopted: a read made in between belongs to the old screen and is refused.
        openGeneration += 1
        accessReloadPending = false
        if clientPreview?.orgID != orgID || clientPreview?.userID != userID { clientPreview = nil }
        currentOrgID = orgID
        currentOrg = current?.id == orgID ? current : nil
        permissions = membership.orgPermissions
        role = membership.role
        // Nothing read for another workspace stays; a failed read leaves the lists empty until `refreshUser` succeeds.
        invalidateGroups(hide: true)
        if let profile, profile.id == userID {
            account = profile
            groups = ScopedGroups(owner: WorkspaceOwner(userID: userID, orgID: orgID), from: profile)
        }
        phase = .ready
        let adopted = await api.commitWorkspaceSwitch(ticket, to: WorkspaceOwner(userID: userID, orgID: orgID))
        guard adopted, await live(), currentOrgID == orgID else {
            // A sign-out or newer switch took over while this one was being adopted; what it installed is not kept.
            if generation == switchGeneration, account?.id == userID, currentOrgID == orgID { leaveWorkspace(notice: nil) }
            await api.endWorkspaceSwitch(ticket)
            throw RequestScopeError.signedOut
        }
        AppConfig.lastOrganizationID = orgID
        await api.endWorkspaceSwitch(ticket)
        guard await live(), currentOrgID == orgID, phase == .ready else { throw RequestScopeError.signedOut }
        onReady?(userID, orgID)
        // The lists did not load with the switch; they are asked for again now the workspace is open.
        if !workspaceGroupsLoaded { Task { await refreshUser() } }
    }

    /// Switch initiated from inside the app (workspace switcher).
    func switchOrganization(_ orgID: String) async throws {
        guard orgID != currentOrgID else { return }
        try await selectOrganization(orgID)
    }

    /// Whether a failed switch may still have moved the session: no answer, or the server failed midway.
    private static func switchOutcomeUnknown(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        guard let error = error as? APIError else { return false }
        switch error {
        case .network, .decoding:
            return true
        case let .server(status, _):
            return status >= 500
        default:
            return false
        }
    }

    /// After an unclear switch, returns to the on-screen workspace within the fence, else opens the picker; caller opens the fence.
    private func recoverUnconfirmedWorkspace(returningTo previous: String?, userID: String, generation: Int, identity: Int, ticket: Int) async {
        func live() async -> Bool {
            let current = await api.identity
            return generation == switchGeneration && account?.id == userID && identity == current
        }
        if let previous {
            let restored: SwitchOrgResponse? = try? await WorkspaceContext.$switchTicket.withValue(ticket) {
                try await api.post("organization/switch/\(previous)")
            }
            guard await live() else { return }
            if restored != nil, phase == .ready, previous == currentOrgID {
                let adopted = await api.commitWorkspaceSwitch(ticket, to: WorkspaceOwner(userID: userID, orgID: previous))
                guard adopted, await live(), phase == .ready, previous == currentOrgID else { return }
                // Everything loaded before was discarded, so the open screens load again.
                openGeneration += 1
                shellRevision += 1
                if clientPreview?.orgID != previous { clientPreview = nil }
                sessionNotice = "That workspace didn't open, so you're still in \(currentOrg?.name ?? "this workspace")."
                return
            }
        }
        await api.commitWorkspaceSwitch(ticket, to: nil)
        guard await live(), phase == .ready || phase == .selectOrg else { return }
        leaveWorkspace(notice: "Warmbly couldn't confirm which workspace opened. Choose one to continue.")
    }

    /// `created` hears the new id as soon as the server makes it, so a later failure is retried by opening it, not creating another.
    func createOrganization(name: String, created: (String) -> Void = { _ in }) async throws {
        let org: Organization = try await api.post("organization", body: ["name": name])
        created(org.id)
        try await loadIdentity()
        try await selectOrganization(org.id)
    }

    // MARK: - Login flow

    func startLogin(email: String, password: String) async throws -> LoginOutcome {
        let tag = await flowStart()
        let result: AuthSession = try await verified(.login, tag) { check in
            // Read at send time, and only for the server this sign-in started on.
            let remembered = tag.origin == APIClient.originKey() ? TrustedDeviceStore.token(origin: tag.origin, email: email) : nil
            return try await self.api.post("auth/login", body: PasswordAuthBody(email: email, password: password, check: check, supportsPasswordChange: true, deviceToken: remembered), authorized: false)
        }
        return try await resolve(result, tag: tag, email: email)
    }

    /// Replaces an issued initial password with the holder's own, then continues the sign-in.
    func chooseInitialPassword(pendingToken: String, password: String) async throws -> LoginOutcome {
        let tag = try requireFlowOrigin(pendingToken)
        let signIn = passwordSignIns[pendingToken].flatMap { $0.origin == tag.origin ? $0 : nil }
        let body = ["pending_token": pendingToken, "password": password]
        let result: AuthSession = try await onServer(tag) {
            try await self.api.post("auth/login/initial-password", body: body, authorized: false)
        }
        // The server forgot every remembered device with the old password.
        if let signIn { TrustedDeviceStore.forget(origin: signIn.origin, email: signIn.email) }
        return try await resolve(result, tag: tag, email: signIn?.email)
    }

    // MARK: - Emailed code

    /// Emails a code to the address and returns the session it confirms. The answer never says whether an account exists.
    func startEmailSignIn(email: String) async throws -> String {
        let tag = await flowStart()
        let invite = invitation(for: email, origin: tag.origin)
        let result: EmailSignInSession = try await verified(.emailSignIn, tag) { check in
            let body = EmailSignInStartBody(email: email, turnstile: check.turnstile, appAttest: check.appAttest, invite: invite)
            return try await self.api.post("auth/email/start", body: body, authorized: false)
        }
        guard tag.origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        guard let session = rememberFlowOrigin(result.session, tag) else {
            throw APIError.decoding(URLError(.cannotParseResponse))
        }
        return session
    }

    /// Signs in with the emailed code. `create` opens an account for an address that has none; without it the server answers `no_account`.
    func verifyEmailSignIn(session: String, code: String, create: Bool) async throws -> EmailSignInOutcome {
        let tag = try requireFlowOrigin(session)
        let body = EmailSignInVerifyBody(session: session, code: code, create: create)
        let result: EmailSignInResult = try await onServer(tag) {
            try await self.api.post("auth/email/verify", body: body, authorized: false)
        }
        if result.twoFARequired == true, let pending = rememberFlowOrigin(result.pendingToken, tag) {
            return .needsTwoFA(pendingToken: pending)
        }
        guard let token = result.token else {
            if result.created == true { return .createdSignedOut }
            throw APIError.decoding(URLError(.cannotParseResponse))
        }
        try await completeLogin(with: token, tag: tag)
        return .loggedIn
    }

    // MARK: - Remembered device

    /// Only a password sign-in's emailed code on its own server may offer "Remember this device" (caller checks `new_device`).
    func canRememberDevice(codeSession: String) -> Bool {
        guard let signIn = passwordSignIns[codeSession] else { return false }
        return signIn.origin == APIClient.originKey() && flowOrigins[codeSession]?.origin == signIn.origin
    }

    /// Forgets this device's remembered trust for the account here, after signing out everywhere or deleting it.
    func forgetRememberedDevice() {
        guard let userID = account?.id else { return }
        TrustedDeviceStore.forget(origin: APIClient.originKey(), userID: userID)
    }

    /// The account, sign-in and server a device-forgetting action started under.
    struct RememberedDeviceOwner: Equatable, Sendable {
        var userID: String
        var email: String
        var identity: Int
        var origin: String
    }

    /// Captured before the action's request, so its late result is applied only to the same account here.
    func rememberedDeviceOwner() async -> RememberedDeviceOwner? {
        guard let account else { return nil }
        let origin = APIClient.originKey()
        let identity = await api.identity
        guard self.account?.id == account.id else { return nil }
        return RememberedDeviceOwner(userID: account.id, email: account.email, identity: identity, origin: origin)
    }

    /// Whether `owner` is still the signed-in account, sign-in and server; checked after the last hop.
    func isCurrent(_ owner: RememberedDeviceOwner) async -> Bool {
        let identity = await api.identity
        return identity == owner.identity && account?.id == owner.userID && APIClient.originKey() == owner.origin
    }

    /// Forgets this device's remembered sign-in for `owner`, only while it is still the account signed in here.
    func forgetRememberedDevice(for owner: RememberedDeviceOwner) async {
        guard await isCurrent(owner) else { return }
        TrustedDeviceStore.forget(origin: owner.origin, userID: owner.userID)
    }

    /// Records which server and address a password sign-in secret belongs to.
    private func notePasswordSignIn(_ secret: String, origin: String, email: String?) {
        guard let email, !TrustedDeviceStore.normalizedEmail(email).isEmpty else { return }
        passwordSignIns[secret] = PasswordSignIn(origin: origin, email: email)
    }

    // MARK: - Sign-in flow origin

    /// Where a new sign-in flow begins: the server configured now, read before any wait.
    func flowStart() async -> FlowTag {
        let origin = APIClient.originKey()
        return FlowTag(origin: origin, identity: await api.identity)
    }

    /// Runs a sign-in step so every request it makes, App Attest's included, reaches only the flow's server.
    func onServer<T>(_ tag: FlowTag, _ body: () async throws -> T) async throws -> T {
        guard tag.origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        return try await WorkspaceContext.$origin.withValue(tag.origin) { try await body() }
    }

    /// Records the server the flow that received a step's secret began on, so the next step only sends it back there.
    @discardableResult
    private func rememberFlowOrigin(_ secret: String?, _ tag: FlowTag) -> String? {
        guard let secret, !secret.isEmpty else { return nil }
        flowOrigins[secret] = tag
        return secret
    }

    /// Refuses a step whose secret came from another server than the one configured now.
    private func requireFlowOrigin(_ secret: String) throws -> FlowTag {
        guard let tag = flowOrigins[secret], tag.origin == APIClient.originKey() else {
            flowOrigins[secret] = nil
            throw SignInFlowError.serverChanged
        }
        return tag
    }

    enum SignInFlowError: LocalizedError {
        case serverChanged

        var errorDescription: String? {
            "The server changed partway through, so nothing more was sent. Start again on this server."
        }
    }

    // MARK: - Human check

    /// What stands in for a captcha on the email paths: nothing, the dev stack's bypass token, or an App Attest proof.
    struct HumanCheck: Sendable {
        var turnstile: String?
        var appAttest: AppAttestClient.Proof?
    }

    enum HumanCheckError: LocalizedError {
        case emailSignInOff

        var errorDescription: String? {
            "This server checks email sign-in, sign-up and password resets with a browser captcha, and App Attest isn't turned on for it, so this app can't pass that check. Use another sign-in method shown here, or ask the server's administrator to turn on App Attest."
        }
    }

    /// Whether the email paths (password sign-in, sign-up, reset) can pass this server's human check from the app.
    nonisolated static func emailChecksPass(captcha: Bool?, appAttest: Bool?) -> Bool {
        if !AppConfig.turnstileToken.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        return captcha != true || appAttest == true
    }

    private struct DeploymentChecks: Decodable {
        var captcha: Bool?
        var appAttest: Bool?

        enum CodingKeys: String, CodingKey {
            case captcha
            case appAttest = "app_attest"
        }
    }

    private struct PasswordAuthBody: Encodable {
        var email: String
        var password: String
        var turnstile: String?
        var appAttest: AppAttestClient.Proof?
        /// Login only: this build can take a `password_change_required` answer.
        var supportsPasswordChange: Bool?
        /// Registration only: the invitation that lets an invite-only server take the signup.
        var invite: String?
        /// Login only: the token this server issued when the user asked it to remember this device.
        var deviceToken: String?

        init(email: String, password: String, check: HumanCheck, supportsPasswordChange: Bool? = nil, invite: String? = nil, deviceToken: String? = nil) {
            self.email = email
            self.password = password
            turnstile = check.turnstile
            appAttest = check.appAttest
            self.supportsPasswordChange = supportsPasswordChange
            self.invite = invite
            self.deviceToken = deviceToken
        }

        enum CodingKeys: String, CodingKey {
            case email, password, turnstile, invite
            case appAttest = "app_attest"
            case supportsPasswordChange = "supports_password_change"
            case deviceToken = "device_token"
        }
    }

    private struct ConfirmBody: Encodable {
        var session: String
        var code: String
        /// Sent only when chosen, so a device is never remembered by accident.
        var rememberDevice: Bool?

        enum CodingKeys: String, CodingKey {
            case session, code
            case rememberDevice = "remember_device"
        }
    }

    private struct EmailSignInStartBody: Encodable {
        var email: String
        var turnstile: String?
        var appAttest: AppAttestClient.Proof?
        /// Used only if this ends up creating an account.
        var invite: String?

        enum CodingKeys: String, CodingKey {
            case email, turnstile, invite
            case appAttest = "app_attest"
        }
    }

    private struct EmailSignInVerifyBody: Encodable {
        var session: String
        var code: String
        var create: Bool
    }

    private struct EmailSignInSession: Decodable {
        var session: String
    }

    private struct EmailSignInResult: Decodable {
        var token: AuthToken?
        var twoFARequired: Bool?
        var pendingToken: String?
        var created: Bool?

        enum CodingKeys: String, CodingKey {
            case token, created
            case twoFARequired = "two_fa_required"
            case pendingToken = "pending_token"
        }
    }

    private struct LogoutBody: Encodable {
        var deviceTokens: [String]

        enum CodingKeys: String, CodingKey {
            case deviceTokens = "device_tokens"
        }
    }

    private struct ResetBody: Encodable {
        var email: String
        var turnstile: String?
        var appAttest: AppAttestClient.Proof?

        enum CodingKeys: String, CodingKey {
            case email, turnstile
            case appAttest = "app_attest"
        }
    }

    /// Read and proven for the flow's server only; a server change while it runs stops it.
    private func humanCheck(_ action: AppAttestClient.Action, _ tag: FlowTag) async throws -> HumanCheck {
        let server = AppConfig.serverOrigin
        guard APIClient.originKey(for: server) == tag.origin else { throw SignInFlowError.serverChanged }
        // The dev bypass is kept per deployment and cleared when the server changes.
        let bypass = AppConfig.turnstileToken.trimmingCharacters(in: .whitespaces)
        if !bypass.isEmpty { return HumanCheck(turnstile: bypass) }
        let checks: DeploymentChecks? = try? await onServer(tag) { try await self.api.get("auth/config", authorized: false) }
        guard tag.origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        guard let checks, checks.captcha == true else { return HumanCheck() }
        guard checks.appAttest == true else { throw HumanCheckError.emailSignInOff }
        return HumanCheck(appAttest: try await appAttest.proof(for: action, server: server))
    }

    /// Runs a captcha-gated call bound to the flow's server, re-registering the attest key once if that server lost it.
    private func verified<T>(_ action: AppAttestClient.Action, _ tag: FlowTag, _ send: (HumanCheck) async throws -> T) async throws -> T {
        let server = AppConfig.serverOrigin
        let check = try await humanCheck(action, tag)
        do {
            return try await onServer(tag) { try await send(check) }
        } catch let error as APIError where error.code == "app_attest_key_unknown" && check.appAttest != nil {
            await appAttest.forgetKey(server: server, keyID: check.appAttest?.keyID)
            let retry = try await humanCheck(action, tag)
            return try await onServer(tag) { try await send(retry) }
        }
    }

    /// Maps a start-of-login response onto an outcome, completing the sign-in
    /// when the backend already resolved it.
    private func resolve(_ result: AuthSession, tag: FlowTag, email: String?) async throws -> LoginOutcome {
        let origin = tag.origin
        guard origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        // Carries code_required false and no token, so it is read first.
        if result.passwordChangeRequired == true {
            guard let pending = rememberFlowOrigin(result.pendingToken, tag) else {
                throw APIError.decoding(URLError(.cannotParseResponse))
            }
            notePasswordSignIn(pending, origin: origin, email: email)
            return .needsNewPassword(pendingToken: pending)
        }
        if result.needsCode {
            guard let session = rememberFlowOrigin(result.session, tag) else {
                throw APIError.decoding(URLError(.cannotParseResponse))
            }
            notePasswordSignIn(session, origin: origin, email: email)
            return .needsCode(session: session)
        }
        if result.twoFARequired == true, let pending = rememberFlowOrigin(result.pendingToken, tag) {
            return .needsTwoFA(pendingToken: pending)
        }
        guard let token = result.token else {
            throw APIError.decoding(URLError(.cannotParseResponse))
        }
        try await completeLogin(with: token, tag: tag)
        return .loggedIn
    }

    /// `rememberDevice` applies only to a password code step (`canRememberDevice`); false forgets that server and address.
    func confirmLogin(session: String, code: String, rememberDevice: Bool = false) async throws -> LoginOutcome {
        let tag = try requireFlowOrigin(session)
        let origin = tag.origin
        let signIn = passwordSignIns[session].flatMap { $0.origin == origin ? $0 : nil }
        let remember = rememberDevice && signIn != nil
        let body = ConfirmBody(session: session, code: code, rememberDevice: remember ? true : nil)
        let result: LoginResult = try await onServer(tag) { try await self.api.post("auth/login/confirm", body: body, authorized: false) }
        guard origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        var trust: PendingTrust?
        if let signIn {
            if remember, let issued = result.deviceToken?.trimmingCharacters(in: .whitespacesAndNewlines), !issued.isEmpty {
                trust = PendingTrust(origin: origin, email: signIn.email, token: issued)
            } else if !remember {
                TrustedDeviceStore.forget(origin: origin, email: signIn.email)
            }
        }
        if result.twoFARequired == true, let pending = rememberFlowOrigin(result.pendingToken, tag) {
            // Kept only until the second factor completes this same sign-in.
            if let trust { pendingTrust[pending] = trust }
            return .needsTwoFA(pendingToken: pending)
        }
        guard let token = result.token else {
            throw APIError.decoding(URLError(.cannotParseResponse))
        }
        try await completeLogin(with: token, tag: tag, trust: trust)
        return .loggedIn
    }

    func verifyTwoFA(pendingToken: String, code: String) async throws {
        let tag = try requireFlowOrigin(pendingToken)
        let body = ["pending_token": pendingToken, "code": code]
        let token: AuthToken = try await onServer(tag) { try await self.api.post("auth/2fa/verify", body: body, authorized: false) }
        try await completeLogin(with: token, tag: tag, trust: pendingTrust[pendingToken])
    }

    /// Installs a token only for its issuing server and opens the account; `trust` is kept once that account is known.
    private func completeLogin(with token: AuthToken, tag: FlowTag, trust: PendingTrust? = nil) async throws {
        let origin = tag.origin
        guard origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        // Checked in the client's own turn: never for another server, and never over a sign-in that took over meanwhile.
        do {
            try await api.installToken(token, issuedBy: origin, startedUnder: tag.identity)
        } catch RequestScopeError.serverChanged {
            throw SignInFlowError.serverChanged
        }
        flowOrigins = [:]
        passwordSignIns = [:]
        pendingTrust = [:]
        launchGeneration += 1
        wasSignedOutBySession = false
        let identity = await api.identity
        let signedIn = FlowTag(origin: origin, identity: identity)
        let fresh: User = try await onServer(signedIn) { try await self.api.get("auth/me") }
        guard identity == (await api.identity) else { throw RequestScopeError.signedOut }
        account = fresh
        if let trust, trust.origin == origin, origin == APIClient.originKey() {
            TrustedDeviceStore.save(token: trust.token, origin: trust.origin, email: trust.email, userID: fresh.id)
        }
        AccountDrafts.adopt(owner: fresh.id)
        let invitation = await acceptPendingInvitation(origin: origin)
        let orgs: ListResponse<OrganizationMember> = try await onServer(signedIn) { try await self.api.get("organization") }
        guard identity == (await api.identity), account?.id == fresh.id else { throw RequestScopeError.signedOut }
        memberships = orgs.data.filter { $0.organization != nil }
        if let invitation { invitationNotice = invitation.notice(memberships: memberships) }
        await enterApp()
    }

    // MARK: - Invitations

    /// A signed-out invitation, accepted by the next sign-in only on its server and for the invited address.
    struct PendingInvitation: Equatable, Sendable {
        var token: String
        var organizationName: String
        var email: String
        var origin: String = APIClient.originKey()
    }

    var pendingInvitation: PendingInvitation?
    /// What became of the last invitation accepted on sign-in, for the screen that lands next.
    var invitationNotice: String?

    private struct AcceptedInvitation: Decodable {
        struct Member: Decodable {
            var organizationID: String?
            enum CodingKeys: String, CodingKey { case organizationID = "organization_id" }
        }

        var member: Member?
    }

    /// What happened to the invitation, settled once the membership list is loaded.
    private enum InvitationResult {
        case joined(String)
        case notUsed(String)
        /// Refused, possibly because signing up already redeemed it; the membership list decides.
        case refused(name: String, reason: String)

        @MainActor
        func notice(memberships: [OrganizationMember]) -> String {
            switch self {
            case let .joined(name):
                return "You joined \(name)."
            case let .notUsed(message):
                return message
            case let .refused(name, reason):
                if memberships.contains(where: { $0.organization?.name == name }) {
                    return "You're a member of \(name)."
                }
                return "You're signed in, but joining \(name) didn't work: \(reason)"
            }
        }
    }

    /// Runs with the new token and the account loaded, before the workspace is chosen, so the joined one opens.
    private func acceptPendingInvitation(origin: String) async -> InvitationResult? {
        guard let invite = pendingInvitation else { return nil }
        pendingInvitation = nil
        let name = invite.organizationName
        guard invite.origin == origin, origin == APIClient.originKey() else {
            return .notUsed("The invitation to \(name) was opened for another server, so it wasn't used here.")
        }
        guard let user else { return nil }
        let invited = invite.email.trimmingCharacters(in: .whitespaces)
        guard invited.isEmpty || invited.caseInsensitiveCompare(user.email) == .orderedSame else {
            return .notUsed("The invitation to \(name) is for \(invited), and you're signed in as \(user.email), so it wasn't used.")
        }
        do {
            let accepted: AcceptedInvitation = try await WorkspaceContext.$origin.withValue(origin) {
                try await api.post("invitations/accept", body: ["token": invite.token], idempotent: true)
            }
            if let orgID = accepted.member?.organizationID { AppConfig.lastOrganizationID = orgID }
            return .joined(name)
        } catch {
            let reason = (error as? APIError)?.errorDescription ?? error.localizedDescription
            return .refused(name: name, reason: reason)
        }
    }

    // MARK: - Passkey sign-in

    /// Finishes a passkey sign-in; the token is refused if the server changed since the ceremony began on `origin`.
    func completePasskeySignIn(with token: AuthToken, origin: String? = nil) async throws {
        let start = await flowStart()
        try await completeLogin(with: token, tag: FlowTag(origin: origin ?? start.origin, identity: start.identity))
    }

    // MARK: - Password reset link

    /// Exchanges an emailed reset link's token for the reset session.
    func openPasswordReset(linkToken: String) async throws -> String {
        struct ResetSession: Decodable { var session: String }
        let tag = await flowStart()
        let result: ResetSession = try await onServer(tag) {
            try await self.api.post("auth/reset-password/session", body: ["token": linkToken], authorized: false)
        }
        guard tag.origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        return rememberFlowOrigin(result.session, tag) ?? result.session
    }

    /// Sets the new password. Every session ends, so the holder signs in again afterwards.
    func confirmPasswordReset(session: String, password: String) async throws {
        let tag = try requireFlowOrigin(session)
        struct Body: Encodable {
            var session: String
            var password: String
            var turnstile: String?
            var appAttest: AppAttestClient.Proof?
            enum CodingKeys: String, CodingKey {
                case session, password, turnstile
                case appAttest = "app_attest"
            }
        }
        let _: EmptyBody = try await verified(.resetPasswordConfirm, tag) { check in
            try await self.api.post("auth/reset-password/confirm",
                                    body: Body(session: session, password: password, turnstile: check.turnstile, appAttest: check.appAttest),
                                    authorized: false)
        }
        flowOrigins[session] = nil
        // The server forgot that account's remembered devices; this device forgets the one it kept for the address asked about there.
        if let email = resetAddresses.removeValue(forKey: tag.origin) {
            TrustedDeviceStore.forget(origin: tag.origin, email: email)
        }
    }

    // MARK: - Sign-in options

    struct BrowserProvider: Hashable, Sendable, Identifiable {
        var id: String
        var label: String
    }

    /// Who may create an account. The server's `registration` string is inverted: "false" is open, "true" closed.
    enum Registration: Equatable, Sendable {
        case open
        /// Only with an invitation sent to the address signing up.
        case inviteOnly
        /// Nobody, not even with an invitation; accounts are made by an administrator.
        case closed

        init(server value: String?, invitesRequired: Bool?) {
            switch value {
            case "true": self = .closed
            case "invite_only": self = .inviteOnly
            case "false": self = invitesRequired == true ? .inviteOnly : .open
            // An unknown answer offers the form; the server still decides each signup.
            default: self = invitesRequired == true ? .inviteOnly : .open
            }
        }
    }

    /// What this server offers beyond the native Apple and Google buttons.
    struct SignInOptions: Equatable, Sendable {
        /// Passkeys are on and their relying party is a host this build is associated with.
        var passkeys = false
        /// The dashboard host the browser sign-ins hand back to, when this build is associated with it.
        var browserHost: String?
        /// Browser-only providers such as single sign-on.
        var browserProviders: [BrowserProvider] = []
        var passwordLogin = true
        /// The email paths' human check can be passed from the app (App Attest, no captcha, or a dev bypass).
        var emailChecksPass = true
        /// The server emails a sign-in code; absent on an older server, which means off.
        var emailCode = false
        /// What the deployment calls itself.
        var brandName = "Warmbly"
        var registration = Registration.open
        /// always, new_device or off.
        var loginCode = "always"
        var emailVerification = true
        /// False when the server writes its mail to a log instead of sending it.
        var mailDelivers = true
        /// The instance has no accounts yet and waits for its operator's first-time setup.
        var setupRequired = false
        var selfHosted = false
        var billingEnabled = true
        var termsURL: URL?
        var privacyURL: URL?

        /// Email and password sign-in, sign-up and reset can be offered at all.
        var emailPasswordAvailable: Bool { passwordLogin && emailChecksPass }
        /// A sign-in code can be emailed and typed here.
        var emailCodeAvailable: Bool { emailCode && emailChecksPass }
    }

    private struct SignInConfigBody: Decodable {
        struct Brand: Decodable {
            var name: String?
            var termsURL: String?
            var privacyURL: String?
            enum CodingKeys: String, CodingKey {
                case name
                case termsURL = "terms_url"
                case privacyURL = "privacy_url"
            }
        }

        var passkeys: Bool?
        var providers: [String]?
        var providerLabels: [String: String]?
        var appURL: String?
        var passwordLogin: Bool?
        var emailSignIn: Bool?
        var registration: String?
        var invitesRequired: Bool?
        var captcha: Bool?
        var appAttest: Bool?
        var loginCode: String?
        var emailVerification: Bool?
        var mailDelivers: Bool?
        var setupRequired: Bool?
        var selfHosted: Bool?
        var billingEnabled: Bool?
        var brand: Brand?

        enum CodingKeys: String, CodingKey {
            case passkeys, providers, registration, captcha, brand
            case providerLabels = "provider_labels"
            case appURL = "app_url"
            case passwordLogin = "password_login"
            case emailSignIn = "email_sign_in"
            case invitesRequired = "invites_required"
            case appAttest = "app_attest"
            case loginCode = "login_code"
            case emailVerification = "email_verification"
            case mailDelivers = "mail_delivers"
            case setupRequired = "setup_required"
            case selfHosted = "self_hosted"
            case billingEnabled = "billing_enabled"
        }
    }

    /// Only an https link the deployment published is opened.
    nonisolated private static func httpsURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw.trimmingCharacters(in: .whitespaces)),
              url.scheme?.lowercased() == "https", url.host() != nil else { return nil }
        return url
    }

    /// Associated web host to the only API origin allowed to route there; a server's own config cannot claim a host.
    nonisolated private static let associatedAPIOrigins: [String: String] = ["app.warmbly.com": AppConfig.cloudOrigin]

    /// The associated web host `appURL` names, but only while the app talks to the API that host belongs to.
    nonisolated static func trustedWebHost(_ appURL: String?) -> String? {
        guard let url = appURL.flatMap({ URL(string: $0) }),
              url.scheme?.lowercased() == "https",
              let host = url.host()?.lowercased(),
              trustsWebHost(host)
        else { return nil }
        return host
    }

    /// Whether passkeys, saved passwords or browser sign-ins for `host` may be used with the server configured now.
    nonisolated static func trustsWebHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), AppConfig.associatedWebHosts.contains(host),
              let origin = associatedAPIOrigins[host]
        else { return false }
        return APIClient.originKey() == origin.lowercased()
    }

    func fetchSignInOptions() async -> SignInOptions? {
        guard let config: SignInConfigBody = try? await api.get("auth/config", authorized: false) else { return nil }
        var options = SignInOptions()
        options.passwordLogin = config.passwordLogin ?? true
        options.emailCode = config.emailSignIn ?? false
        if let name = config.brand?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { options.brandName = name }
        options.emailChecksPass = Self.emailChecksPass(captcha: config.captcha, appAttest: config.appAttest)
        options.registration = Registration(server: config.registration, invitesRequired: config.invitesRequired)
        options.loginCode = config.loginCode ?? "always"
        options.emailVerification = config.emailVerification ?? true
        options.mailDelivers = config.mailDelivers ?? true
        options.setupRequired = config.setupRequired ?? false
        options.selfHosted = config.selfHosted ?? false
        options.billingEnabled = config.billingEnabled ?? true
        options.termsURL = Self.httpsURL(config.brand?.termsURL)
        options.privacyURL = Self.httpsURL(config.brand?.privacyURL)
        if let host = Self.trustedWebHost(config.appURL) {
            options.browserHost = host
            options.passkeys = config.passkeys == true
            // Google and Apple have their own native buttons.
            options.browserProviders = (config.providers ?? [])
                .filter { $0 != "google" && $0 != "apple" }
                .map { BrowserProvider(id: $0, label: config.providerLabels?[$0] ?? ($0 == "oidc" ? "Single sign-on" : $0.capitalized)) }
        }
        return options
    }

    // MARK: - Social sign-in

    /// Which social providers this backend supports (drives button visibility).
    func fetchAuthProviders() async -> AuthProvidersInfo? {
        try? await api.get("auth/providers", authorized: false)
    }

    /// Apple shares the user's name only with the app, never inside the
    /// identity token, so it rides along for first-sign-in profile prefill.
    /// The authorization code lets an account deletion revoke the sign-in at Apple.
    func signInWithApple(identityToken: String, authorizationCode: String?, firstName: String?, lastName: String?) async throws -> SocialOutcome {
        let tag = await flowStart()
        var body = ["identity_token": identityToken]
        if let authorizationCode { body["authorization_code"] = authorizationCode }
        if let firstName, !firstName.isEmpty { body["first_name"] = firstName }
        if let lastName, !lastName.isEmpty { body["last_name"] = lastName }
        let result: LoginResult = try await onServer(tag) { try await self.api.post("auth/apple", body: body, authorized: false) }
        return try await resolve(social: result, tag: tag)
    }

    func signInWithGoogle(idToken: String) async throws -> SocialOutcome {
        let tag = await flowStart()
        let result: LoginResult = try await onServer(tag) { try await self.api.post("auth/google", body: ["id_token": idToken], authorized: false) }
        return try await resolve(social: result, tag: tag)
    }

    private struct BrowserSignInConfig: Decodable {
        var providers: [String]?
        var appURL: String?

        enum CodingKeys: String, CodingKey {
            case providers
            case appURL = "app_url"
        }
    }

    /// The native providers plus, when this backend's dashboard is on a host
    /// the app is associated with, the website's own Google sign-in.
    func fetchSignInProviders() async -> AuthProvidersInfo? {
        async let native = fetchAuthProviders()
        async let config: BrowserSignInConfig? = try? api.get("auth/config", authorized: false)
        var browserHost: String?
        if let config = await config,
           config.providers?.contains("google") == true,
           let host = Self.trustedWebHost(config.appURL)
        {
            browserHost = host
        }
        // Unknown native providers keep Apple optimistic, as a nil answer does.
        var info = await native ?? (browserHost == nil ? nil : AuthProvidersInfo(apple: .init(enabled: true)))
        info?.googleBrowserHost = browserHost
        return info
    }

    struct BrowserSignIn: Decodable, Sendable {
        var url: URL
        /// Stays on the device and is presented again at the exchange.
        var binding: String
    }

    /// The website's sign-in for `provider`; the backend's callback ends on `<app_url>/auth/sso?code=`.
    func beginBrowserSignIn(_ provider: String) async throws -> BrowserSignIn {
        let tag = await flowStart()
        let begun: BrowserSignIn = try await onServer(tag) { try await self.api.post("auth/\(provider)/begin", authorized: false) }
        guard tag.origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        rememberFlowOrigin(begun.binding, tag)
        return begun
    }

    func finishBrowserSignIn(code: String, binding: String) async throws -> SocialOutcome {
        let tag = try requireFlowOrigin(binding)
        let result: LoginResult = try await onServer(tag) {
            try await self.api.post("auth/sso/exchange", body: ["code": code, "binding": binding], authorized: false)
        }
        return try await resolve(social: result, tag: tag)
    }

    func confirmSSOLink(pendingToken: String, password: String) async throws -> SocialOutcome {
        let tag = try requireFlowOrigin(pendingToken)
        let body = ["pending_token": pendingToken, "password": password]
        let result: LoginResult = try await onServer(tag) { try await self.api.post("auth/sso/link", body: body, authorized: false) }
        return try await resolve(social: result, tag: tag)
    }

    /// Social sign-in runs the same 2FA gate as password login, and an address
    /// that already has a password asks for it before the identity is linked.
    private func resolve(social result: LoginResult, tag: FlowTag) async throws -> SocialOutcome {
        guard tag.origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        if result.twoFARequired == true, let pending = rememberFlowOrigin(result.pendingToken, tag) {
            return .needsTwoFA(pendingToken: pending)
        }
        if result.linkRequired == true, let pending = rememberFlowOrigin(result.pendingToken, tag) {
            return .needsLink(SSOLinkChallenge(pendingToken: pending, email: result.linkEmail ?? "", provider: result.linkProvider ?? ""))
        }
        guard let token = result.token else {
            throw APIError.decoding(URLError(.cannotParseResponse))
        }
        try await completeLogin(with: token, tag: tag)
        return .loggedIn
    }

    // MARK: - Registration

    /// The pending invitation's token, only for the server it was opened for and the address it was sent to.
    private func invitation(for email: String, origin: String) -> String? {
        guard let invitation = pendingInvitation, invitation.origin == origin else { return nil }
        let invited = invitation.email.trimmingCharacters(in: .whitespaces)
        guard invited.isEmpty || invited.caseInsensitiveCompare(email.trimmingCharacters(in: .whitespaces)) == .orderedSame else { return nil }
        return invitation.token
    }

    /// Creates the account at once where the deployment has email verification off, else emails a code.
    func startRegister(email: String, password: String) async throws -> SignUpOutcome {
        let tag = await flowStart()
        let invite = invitation(for: email, origin: tag.origin)
        let result: AuthSession = try await verified(.register, tag) { check in
            try await self.api.post("auth/register", body: PasswordAuthBody(email: email, password: password, check: check, invite: invite), authorized: false)
        }
        guard tag.origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        if result.needsCode {
            guard let session = rememberFlowOrigin(result.session, tag) else {
                throw APIError.decoding(URLError(.cannotParseResponse))
            }
            return .needsCode(session: session)
        }
        return try await registered(result, tag: tag)
    }

    /// Confirms the emailed code. Current servers sign the new account in; an older one answers with nothing.
    func confirmRegister(session: String, code: String) async throws -> SignUpOutcome {
        let tag = try requireFlowOrigin(session)
        let body = ["session": session, "code": code]
        let result: AuthSession?
        do {
            result = try await onServer(tag) { try await self.api.post("auth/register/confirm", body: body, authorized: false) }
        } catch APIError.decoding {
            result = nil
        }
        return try await registered(result, tag: tag)
    }

    private func registered(_ result: AuthSession?, tag: FlowTag) async throws -> SignUpOutcome {
        guard let token = result?.token else { return .created }
        try await completeLogin(with: token, tag: tag)
        return .loggedIn
    }

    func requestPasswordReset(email: String) async throws {
        let tag = await flowStart()
        let _: EmptyBody = try await verified(.resetPassword, tag) { check in
            try await self.api.post("auth/reset-password", body: ResetBody(email: email, turnstile: check.turnstile, appAttest: check.appAttest), authorized: false)
        }
        if !TrustedDeviceStore.normalizedEmail(email).isEmpty { resetAddresses[tag.origin] = email }
    }

    // MARK: - Password change

    private struct PasswordChangeBody: Encodable {
        var currentPassword: String
        var newPassword: String
        /// Sent only when chosen, so it is never true by accident.
        var revokeAPICredentials: Bool?

        enum CodingKeys: String, CodingKey {
            case currentPassword = "current_password"
            case newPassword = "new_password"
            case revokeAPICredentials = "revoke_api_credentials"
        }
    }

    /// Changes the password; the replacement session takes over first. `revokeAPICredentials` also ends app authorizations and API keys.
    func changePassword(current: String, new: String, revokeAPICredentials: Bool = false) async throws {
        guard let userID = account?.id else { throw RequestScopeError.signedOut }
        let identity = await api.identity
        let origin = APIClient.originKey()
        let body = PasswordChangeBody(currentPassword: current, newPassword: new, revokeAPICredentials: revokeAPICredentials ? true : nil)
        let replaced = try await api.reissuingSession("auth/me/password", body: body)
        // The server forgot every remembered device with the old password.
        TrustedDeviceStore.forget(origin: origin, userID: userID)
        let now = await api.identity
        guard replaced != nil, identity == now, account?.id == userID else { return }
        await sessionRenewed()
    }

    /// The same account holds a new session: reload what depends on it and reconnect what holds the old one.
    private func sessionRenewed() async {
        guard let userID = account?.id else { return }
        let identity = await api.identity
        await refreshUser()
        await refreshMembership()
        // A sign-out or another sign-in since, even by the same account, is not reconnected as this one.
        let now = await api.identity
        guard account?.id == userID, identity == now else { return }
        dropClientPreviewForSignIn()
        onSessionRenewed?(userID, phase == .ready ? currentOrgID : nil)
    }

    // MARK: - Logout

    func logout() async {
        let owner = account?.id
        // The server this sign-in belongs to, read before any wait.
        let origin = APIClient.originKey()
        let identity = await api.identity
        // Unregister pushes while still signed in; bounded, and a failure never holds the sign-out back.
        if owner != nil { await beforeSignOut?(identity) }
        // The server forgets the devices this account remembered here; only this server's tokens are named to it.
        let remembered = owner.map { TrustedDeviceStore.tokens(origin: origin, userID: $0) } ?? []
        // Only the sign-in being ended is logged out; one that replaced it meanwhile is left alone.
        // Treat a 401 on logout as already logged out.
        // Bound to the sign-in and the server it belongs to: the revocation and its device tokens go nowhere else.
        let _: EmptyBody? = try? await WorkspaceContext.$identity.withValue(identity) {
            try await WorkspaceContext.$origin.withValue(origin) {
                try await WorkspaceContext.$owner.withValue(nil) { () async throws -> EmptyBody in
                    if remembered.isEmpty { return try await api.post("auth/logout") }
                    return try await api.post("auth/logout", body: LogoutBody(deviceTokens: remembered))
                }
            }
        }
        let now = await api.identity
        let signedIn = await api.hasToken
        // A new sign-in replaced this one meanwhile: it is left alone. A sign-in that already ended still clears here.
        guard identity == now || !signedIn else { return }
        // Signing out forgets this device here too, whether or not the server could be told.
        if let owner { TrustedDeviceStore.forget(origin: origin, userID: owner) }
        wasSignedOutBySession = false
        await clearSession()
        // A deliberate sign-out removes this account's unsaved drafts, including late writes, unless the account is back by then.
        if let owner {
            AccountDrafts.purge(owner: owner)
            Task {
                try? await Task.sleep(for: .seconds(3))
                AccountDrafts.purgeIfSignedOut(owner: owner)
            }
        }
    }

    /// `identity` is the client's identity once the failed sign-in ended; a newer sign-in since then is left alone.
    private func handleAuthFailure(replacedBy identity: Int) {
        Task {
            guard identity == (await api.identity) else { return }
            // Only flag it when the user was actually inside the app; a failed
            // bootstrap already lands on sign-in without needing a banner.
            if phase == .ready || phase == .selectOrg || phase == .onboarding {
                wasSignedOutBySession = true
            }
            await clearSession()
        }
    }

    private func clearSession() async {
        await api.setToken(nil)
        // A switch still running belongs to the session that ended; it changes nothing from here.
        switchGeneration += 1
        isSwitchingOrganization = false
        openGeneration += 1
        accessReloadPending = false
        dropClientPreviewForSignIn()
        account = nil
        invalidateGroups(hide: true)
        memberships = []
        currentOrgID = nil
        currentOrg = nil
        permissions = []
        role = nil
        productTourOpen = false
        invitationNotice = nil
        sessionNotice = nil
        flowOrigins = [:]
        passwordSignIns = [:]
        pendingTrust = [:]
        serverBillingGeneration += 1
        serverBilling = nil
        serverBillingRead = nil
        phase = .loggedOut
        onLoggedOut?()
    }
}

/// Per-account unsaved editing drafts at `<folder>/<ownerKey>/…` or `<folder>/<ownerKey>-…`; anything else is left alone.
enum AccountDrafts {
    static let folders = ["AutomationDrafts", "FormDrafts", "ReplyDrafts"]
    private static let ownerDefaultsKey = "drafts_owner_id"

    /// The account id as a file name: letters, digits and dashes only.
    nonisolated static func ownerKey(_ userID: String) -> String {
        String(userID.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" }.map(Character.init))
    }

    /// Records the account now signed in; a different one signing in first removes the drafts the last one left.
    static func adopt(owner userID: String) {
        let previous = UserDefaults.standard.string(forKey: ownerDefaultsKey)
        if let previous, previous != userID { purge(owner: previous) }
        UserDefaults.standard.set(userID, forKey: ownerDefaultsKey)
    }

    /// A second pass for writes that landed after a sign-out, skipped once that account is back.
    static func purgeIfSignedOut(owner userID: String) {
        guard UserDefaults.standard.string(forKey: ownerDefaultsKey) != userID else { return }
        purge(owner: userID)
    }

    /// Removes only what is filed under `userID`.
    static func purge(owner userID: String) {
        let owner = ownerKey(userID)
        // A short or empty key could match another account's prefix.
        guard owner.count >= 8 else { return }
        let manager = FileManager.default
        if let base = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            for folder in folders {
                let root = base.appendingPathComponent(folder, isDirectory: true)
                guard let items = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { continue }
                for item in items where item.lastPathComponent == owner || item.lastPathComponent.hasPrefix(owner + "-") {
                    try? manager.removeItem(at: item)
                }
            }
        }
        if UserDefaults.standard.string(forKey: ownerDefaultsKey) == userID {
            UserDefaults.standard.removeObject(forKey: ownerDefaultsKey)
        }
    }
}

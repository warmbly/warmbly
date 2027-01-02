import Foundation
import Observation
import SwiftUI

/// Where a request to open something came from.
enum AppLinkSource: Sendable {
    /// A screen inside the app, chosen by the member on screen.
    case inApp
    /// A universal link or a URL the system handed the app.
    case link
    /// A tapped push notification.
    case push
}

/// One request to open a route, bound to the server, account and workspace it was made for.
struct AppLinkRequest: Identifiable, Equatable {
    let id = UUID()
    var route: AppRoute
    let source: AppLinkSource
    /// The server it arrived for; it never opens against another.
    let origin: String
    /// The account it is for. Nil only for a link that arrived before any session was known.
    var userID: String?
    /// The workspace that owns the destination; nil means the one open when it is shown.
    var orgID: String?
    /// A push from an older server named no workspace: the link is matched against the account's feed first.
    var feedLink: String?
    let receivedAt: Date
    /// The session token it arrived under; a sign-in review never outlives that session.
    var sessionEpoch = 0
    /// It arrived before anyone had signed in, so it lasts as long as an approval code does.
    var heldForSignIn = false

    /// How long it may wait for a session, a switch or a matching feed row.
    var lifetime: TimeInterval { heldForSignIn ? 600 : 300 }

    static func == (lhs: AppLinkRequest, rhs: AppLinkRequest) -> Bool { lhs.id == rhs.id }
}

/// A tab the shell is asked to select; the nonce lets the same tab be asked twice.
struct AppTabRequest: Equatable {
    let tab: AppTab
    let nonce = UUID()
}

/// A switch the member is asked to confirm before a request opens in another workspace.
struct AppLinkSwitchPrompt: Identifiable {
    var id: UUID { request.id }
    let request: AppLinkRequest
    let orgID: String
}

/// The one routed request waiting for a surface to show it on, or for the member's answer there.
struct AppRoutingOffer: Identifiable {
    enum Ask {
        /// A destination to present.
        case open(AppLinkRequest)
        /// A switch to confirm first.
        case switchTo(AppLinkSwitchPrompt)
        /// A tab behind a routed page: the page closes only if the member says so.
        case tab(AppLinkRequest, AppTab)
    }

    let id = UUID()
    let ask: Ask
    /// The surface asking the member; nil while every surface is covered, when it waits in the banner.
    var host: UUID?

    var request: AppLinkRequest {
        switch ask {
        case let .open(request), let .tab(request, _): request
        case let .switchTo(prompt): prompt.request
        }
    }
}

/// Opens links and pushes for their own account, server and workspace (switching only on confirmation); never across sessions.
@MainActor
@Observable
final class AppRouter {
    /// Waiting for a ready shell, a finished switch or a feed match.
    private(set) var pending: AppLinkRequest?
    /// Routed destinations on screen, keyed by the surface that presented each, with the workspace it opened in.
    private(set) var presentations: [UUID: (request: AppLinkRequest, orgID: String?)] = [:]
    /// The one request needing a surface or an answer; a newer one replaces it.
    private(set) var offer: AppRoutingOffer?
    /// An invitation or reset link opened while signed out.
    var signedOutLink: AppLinkRequest?
    /// A tab the shell should select.
    private(set) var tabRequest: AppTabRequest?
    /// Bumped when the member chose to close routed pages so a tab behind them shows.
    private(set) var closeSurfaces = 0
    /// Why a request was not opened, shown once, on the surface on top when it was set.
    private var noticeState: (text: String, host: UUID?)?

    var notice: String? {
        get { noticeState?.text }
        set { noticeState = newValue.map { (text: $0, host: uncoveredHost()) } }
    }

    /// The surface the notice is shown on; nil means the banner.
    var noticeHost: UUID? { noticeState?.host }

    /// The approval opened while signed out, shown once they're in.
    var awaitingSignIn: AppLinkRequest? { pending.flatMap { $0.heldForSignIn ? $0 : nil } }

    @ObservationIgnored private weak var env: AppEnvironment?
    /// The dashboard address (`app_url`) each server publishes, read once per server.
    @ObservationIgnored private var dashboards: [String: URL] = [:]
    /// The request a confirmed switch is running for; nothing else resolves meanwhile.
    @ObservationIgnored private var switching: UUID?
    /// The account the router last saw; another one drops everything held for the previous.
    @ObservationIgnored private var lastUserID: String?
    /// The server the router last saw; another one invalidates every answer still in flight.
    @ObservationIgnored private var lastOrigin: String?
    @ObservationIgnored private var attached = false
    /// Bumped at every sign-out, account change and server change; an answer from before is ignored.
    @ObservationIgnored private var epoch = 0
    /// Bumped at every session token replacement; a review that arrived under the old token is dropped.
    @ObservationIgnored private var sessionEpoch = 0
    /// Bumped at every request received; an asynchronous answer for an older request never enqueues.
    @ObservationIgnored private var sequence = 0
    /// Surfaces that can present, by id.
    @ObservationIgnored private var hosts: [UUID: (probe: AppRoutingProbe, order: Int, isShell: Bool)] = [:]
    @ObservationIgnored private var hostOrder = 0

    // MARK: Lifecycle

    /// Called once; chains sign-out and replacement callbacks so nothing held for one sign-in survives into the next.
    func attach(_ env: AppEnvironment) {
        guard !attached else { return }
        attached = true
        self.env = env
        let loggedOut = env.session.onLoggedOut
        env.session.onLoggedOut = { [weak self] in
            loggedOut?()
            self?.sessionEnded()
        }
        let renewed = env.session.onSessionRenewed
        env.session.onSessionRenewed = { [weak self] userID, orgID in
            renewed?(userID, orgID)
            self?.sessionReplaced()
        }
        PushManager.shared.bindAccount { [weak env] in
            guard let session = env?.session, session.phase != .loggedOut else { return nil }
            return session.user?.id
        }
        PushManager.shared.onTap { [weak self] tap in self?.receive(tap) }
    }

    /// Everything held for the sign-in that ended goes, sign-in reviews included.
    private func sessionEnded() {
        epoch += 1
        sessionEpoch += 1
        pending = nil
        presentations = [:]
        offer = nil
        switching = nil
        tabRequest = nil
        lastUserID = nil
        noticeState = nil
        PendingSignInReview.shared.clear()
    }

    /// The same account got a new session token: approvals and reviews held for the old one are dropped.
    private func sessionReplaced() {
        sessionEpoch += 1
        PendingSignInReview.shared.clear()
        presentations = presentations.filter { !Self.isReview($0.value.request) }
        if pending.map(Self.isReview) == true { pending = nil }
        if let offer, Self.isReview(offer.request) { self.offer = nil }
    }

    private static func isReview(_ request: AppLinkRequest) -> Bool {
        switch request.route {
        case .oauthReview, .cliReview, .slackLink: true
        default: false
        }
    }

    /// The session's phase, account, server or workspace moved; called by the shell host on each change.
    func sessionChanged() {
        guard let env else { return }
        let session = env.session
        if session.phase != .loggedOut { signedOutLink = nil }
        if session.phase == .loggedOut {
            // A request made while signed in never waits across a sign-in.
            if pending?.userID != nil { pending = nil }
            presentations = [:]
            offer = nil
        }
        if let user = session.user?.id {
            if let lastUserID, lastUserID != user { sessionEnded() }
            lastUserID = user
        }
        let origin = APIClient.originKey()
        if let lastOrigin, lastOrigin != origin { epoch += 1 }
        lastOrigin = origin
        if pending?.origin != nil, pending?.origin != origin { pending = nil }
        if signedOutLink?.origin != nil, signedOutLink?.origin != origin { signedOutLink = nil }
        presentations = presentations.filter { $0.value.request.origin == origin }
        if let offer, offer.request.origin != origin { self.offer = nil }
        resolve()
    }

    /// After a rebuild, closes destinations for another workspace or account and reshows a held sign-in review once.
    func shellRebuilt() {
        guard let env else { return }
        let session = env.session
        presentations = presentations.filter { $0.value.orgID == session.currentOrgID && $0.value.request.userID == session.user?.id }
        if let offer, case let .open(request) = offer.ask, request.route.scope == .workspace, request.orgID != session.currentOrgID {
            self.offer = nil
        }
        if session.phase == .ready, !session.isSwitchingOrganization, let review = PendingSignInReview.shared.take(for: session) {
            let route: AppRoute = switch review {
            case let .oauth(params): .oauthReview(params: params)
            case let .cli(code): .cliReview(code: code)
            }
            // Taken once; it waits in the banner rather than being taken again when a surface is covered.
            deliver(.open(AppLinkRequest(route: route, source: .inApp, origin: APIClient.originKey(), userID: session.user?.id,
                                         orgID: session.currentOrgID, receivedAt: .now, sessionEpoch: sessionEpoch)))
        }
        resolve()
        retryOffer()
    }

    // MARK: Entry points

    /// A URL the system opened the app with (a universal link). Only this server's dashboard is read.
    func open(url: URL) {
        let origin = APIClient.originKey()
        let receivedAt = Date.now
        // Bound at receipt: the account and workspace on screen now, or the session still loading.
        let userID = knownUserID
        let orgID = userID != nil && env?.session.phase == .ready ? env?.session.currentOrgID : nil
        let ticket = nextTicket()
        Task {
            let result = await parse(origin: origin, relative: false) { dashboard in
                AppLinkParser.parse(url, dashboard: dashboard)
            }
            guard isCurrent(ticket), origin == APIClient.originKey(), userID == nil || userID == knownUserID else { return }
            switch result {
            case let .success(route):
                enqueue(AppLinkRequest(route: route, source: .link, origin: origin, userID: userID, orgID: route.scope == .workspace ? orgID : nil,
                                       receivedAt: receivedAt, sessionEpoch: sessionEpoch))
            case let .failure(refusal):
                notice = Self.describe(refusal)
            }
        }
    }

    /// A link a notification row carries, for the account and workspace the row names.
    func open(link: String, userID: String?, orgID: String?) {
        guard let env, let user = env.session.user?.id else { return }
        guard userID == nil || userID == user else {
            notice = "That notification belongs to another account."
            return
        }
        let origin = APIClient.originKey()
        let receivedAt = Date.now
        let ticket = nextTicket()
        Task {
            let result = await parse(origin: origin, relative: link.hasPrefix("/")) { dashboard in
                AppLinkParser.parse(link, dashboard: dashboard)
            }
            guard isCurrent(ticket), origin == APIClient.originKey(), env.session.user?.id == user else { return }
            switch result {
            case let .success(route):
                if route.scope == .workspace, orgID == nil {
                    notice = "This notification doesn't say which workspace it came from. Open that workspace, then find the item there."
                    return
                }
                enqueue(AppLinkRequest(route: route, source: .inApp, origin: origin, userID: user, orgID: orgID,
                                       receivedAt: receivedAt, sessionEpoch: sessionEpoch))
            case let .failure(refusal):
                notice = Self.describe(refusal)
            }
        }
    }

    /// A screen inside the app opens `route` in `orgID` (nil for the workspace on screen).
    func open(_ route: AppRoute, in orgID: String? = nil) {
        guard let env, let user = env.session.user?.id else { return }
        _ = nextTicket()
        enqueue(AppLinkRequest(route: route, source: .inApp, origin: APIClient.originKey(), userID: user,
                               orgID: orgID ?? env.session.currentOrgID, receivedAt: .now, sessionEpoch: sessionEpoch))
    }

    /// The member confirmed a switch elsewhere (an `AppLinkButton`): switch, then open once the shell is ready.
    func switchAndOpen(_ route: AppRoute, in orgID: String) {
        guard let env, let user = env.session.user?.id else { return }
        _ = nextTicket()
        let request = AppLinkRequest(route: route, source: .inApp, origin: APIClient.originKey(), userID: user, orgID: orgID,
                                     receivedAt: .now, sessionEpoch: sessionEpoch)
        runSwitch(AppLinkSwitchPrompt(request: request, orgID: orgID))
    }

    /// A tapped push opens only for the signed-in member; a digest or unnamed push opens notifications.
    func receive(_ tap: PushTap) {
        guard tap.origin == APIClient.originKey() else { return }
        _ = nextTicket()
        let feed = AppRoute.settings(.notifications)
        guard tap.count <= 1, let link = tap.link, !link.isEmpty, let userID = tap.userID else {
            enqueue(AppLinkRequest(route: feed, source: .push, origin: tap.origin, userID: tap.userID, orgID: nil,
                                   receivedAt: tap.receivedAt, sessionEpoch: sessionEpoch))
            return
        }
        // Server links are relative; anything else falls back to the feed rather than being trusted.
        guard link.hasPrefix("/"), case let .success(route) = AppLinkParser.parse(link, dashboard: nil) else {
            enqueue(AppLinkRequest(route: feed, source: .push, origin: tap.origin, userID: userID, orgID: nil,
                                   receivedAt: tap.receivedAt, sessionEpoch: sessionEpoch))
            return
        }
        var request = AppLinkRequest(route: route, source: .push, origin: tap.origin, userID: userID, orgID: tap.organizationID,
                                     receivedAt: tap.receivedAt, sessionEpoch: sessionEpoch)
        if route.scope == .workspace, tap.organizationID == nil { request.feedLink = link }
        enqueue(request)
    }

    // MARK: Switching

    func isMember(of orgID: String) -> Bool {
        env?.session.memberships.contains { $0.organizationID == orgID } ?? false
    }

    func workspaceName(_ orgID: String) -> String {
        env?.session.memberships.first { $0.organizationID == orgID }?.organization?.name ?? "that workspace"
    }

    func switchTitle(to orgID: String, name: String? = nil) -> String {
        "Switch to \(name ?? workspaceName(orgID))?"
    }

    func switchMessage(to orgID: String) -> String {
        var message = "This opens in \(workspaceName(orgID)). The app switches workspace, and anything open in the current one closes."
        if env?.session.memberships.first(where: { $0.organizationID == orgID })?.accessScope == "restricted" {
            message += " Your access there is limited to the campaigns and mailboxes you were granted."
        }
        if !WorkspaceActivity.shared.idle {
            message += " You have an edit open here; finish or close it first if you want to keep it."
        }
        return message
    }

    /// The member answered a switch prompt shown for `offerID`.
    func answerSwitch(_ offerID: UUID, confirmed: Bool) {
        guard let offer, offer.id == offerID, case let .switchTo(prompt) = offer.ask else { return }
        self.offer = nil
        guard confirmed else { return }
        guard alive(prompt.request) else {
            notice = "That link waited too long. Open it again."
            return
        }
        runSwitch(prompt)
    }

    /// The member answered whether to close routed pages so the tab behind them shows.
    func answerTab(_ offerID: UUID, confirmed: Bool) {
        guard let offer, offer.id == offerID, case let .tab(request, tab) = offer.ask else { return }
        self.offer = nil
        guard confirmed, let env else { return }
        guard alive(request), request.route.scope == .account || request.orgID == env.session.currentOrgID else {
            notice = "That link waited too long, or the workspace changed. Open it again."
            return
        }
        guard request.route.allowed(env) else {
            notice = denial(request.route)
            return
        }
        closeSurfaces += 1
        tabRequest = AppTabRequest(tab: tab)
    }

    private func runSwitch(_ prompt: AppLinkSwitchPrompt) {
        guard let env, switching == nil, !env.session.isSwitchingOrganization else { return }
        let session = env.session
        guard prompt.request.userID == session.user?.id, prompt.request.origin == APIClient.originKey(), isMember(of: prompt.orgID) else {
            notice = "That workspace isn't one of yours on this account."
            return
        }
        var request = prompt.request
        request.orgID = prompt.orgID
        pending = request
        switching = request.id
        let started = epoch
        Task {
            do {
                try await session.switchOrganization(prompt.orgID)
            } catch {
                if pending?.id == request.id { pending = nil }
                if started == epoch { notice = (error as? APIError)?.errorDescription ?? error.localizedDescription }
            }
            if switching == request.id { switching = nil }
            guard started == epoch else { return }
            resolve()
        }
    }

    // MARK: Resolution

    private var knownUserID: String? {
        guard let env, env.session.phase != .loggedOut, env.session.phase != .launching else { return nil }
        return env.session.user?.id
    }

    /// A receipt for one incoming request: the scope it was received in, valid while nothing newer arrived.
    private struct Ticket {
        let epoch: Int
        let sequence: Int
    }

    private func nextTicket() -> Ticket {
        sequence += 1
        return Ticket(epoch: epoch, sequence: sequence)
    }

    private func isCurrent(_ ticket: Ticket) -> Bool {
        ticket.epoch == epoch && ticket.sequence == sequence
    }

    private func alive(_ request: AppLinkRequest) -> Bool {
        request.origin == APIClient.originKey() && Date.now.timeIntervalSince(request.receivedAt) < request.lifetime
            && (request.userID == nil || request.userID == env?.session.user?.id)
    }

    private func enqueue(_ request: AppLinkRequest) {
        pending = request
        resolve()
    }

    /// Takes a held approval off the sign-in screen once it is too old to open.
    private func expireHeld(_ request: AppLinkRequest) {
        Task {
            try? await Task.sleep(for: .seconds(request.lifetime - Date.now.timeIntervalSince(request.receivedAt)))
            guard let pending, pending.id == request.id, pending.heldForSignIn else { return }
            self.pending = nil
            notice = "The request you opened has expired. Open its link again."
        }
    }

    /// Opens the pending request when the shell can show it, or decides it never will.
    func resolve() {
        guard let env, var request = pending, switching == nil else { return }
        let session = env.session
        guard request.origin == APIClient.originKey(), Date.now.timeIntervalSince(request.receivedAt) < request.lifetime else {
            pending = nil
            return
        }
        switch session.phase {
        case .launching, .unreachable, .onboarding, .selectOrg:
            return
        case .loggedOut:
            if request.source == .link, request.userID == nil, Self.isReview(request) {
                guard !request.heldForSignIn else { return }
                request.heldForSignIn = true
                pending = request
                expireHeld(request)
                return
            }
            pending = nil
            if request.route.opensSignedOut, request.userID == nil {
                signedOutLink = request
            } else if request.source == .link {
                notice = "Sign in, then open the link again."
            }
            return
        case .ready:
            break
        }
        // A client view still choosing its role grants nothing yet; decide once it has one.
        guard !session.isSwitchingOrganization, session.activeClientPreview?.pending != true,
              let user = session.user?.id, let current = session.currentOrgID else { return }

        if request.userID == nil {
            // A link that arrived while the stored session was still loading opens for that session only.
            request.userID = user
            request.sessionEpoch = sessionEpoch
        }
        guard request.userID == user else {
            pending = nil
            if request.source != .push { notice = "That link is for another account." }
            return
        }
        if Self.isReview(request), request.sessionEpoch != sessionEpoch {
            pending = nil
            notice = "Your session was renewed while that request waited. Open it again to review it."
            return
        }
        switch request.route {
        case .invitation:
            request.route = .settings(.invitations)
        case .passwordReset:
            pending = nil
            notice = "You're signed in. To use a reset link, sign out first. You can change your password in Security."
            return
        default:
            break
        }

        if let link = request.feedLink {
            pending = nil
            matchFeed(link, for: request)
            return
        }

        if request.route.scope == .workspace {
            let target = request.orgID ?? current
            if target != current {
                pending = nil
                guard isMember(of: target) else {
                    notice = "That belongs to a workspace you aren't a member of."
                    return
                }
                deliver(.switchTo(AppLinkSwitchPrompt(request: request, orgID: target)))
                return
            }
            request.orgID = current
        }
        pending = nil
        guard request.route.allowed(env) else {
            notice = denial(request.route)
            return
        }
        if let tab = request.route.tab {
            deliver(.tab(request, tab))
            return
        }
        deliver(.open(request))
    }

    private func denial(_ route: AppRoute) -> String {
        let place = env?.session.currentOrgID.map(workspaceName) ?? "this workspace"
        return "Your access in \(place) doesn't include \(route.title.lowercased()). A workspace admin can change your role."
    }

    // MARK: Surfaces

    /// Puts `ask` in the one offer slot (replacing an older one) and shows it on the surface on top, if any.
    private func deliver(_ ask: AppRoutingOffer.Ask) {
        let next = AppRoutingOffer(ask: ask)
        offer = next
        place(next.id, retries: 0)
        let remaining = next.request.lifetime - Date.now.timeIntervalSince(next.request.receivedAt)
        // One timer per offer: a waiting banner goes when the request expires.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, remaining)))
            guard let self, offer?.id == next.id, offer?.host == nil else { return }
            offer = nil
        }
    }

    private func place(_ offerID: UUID, retries: Int) {
        guard let env, var current = offer, current.id == offerID else { return }
        guard alive(current.request) else {
            offer = nil
            return
        }
        let request = current.request
        if case .open = current.ask, request.route.scope == .workspace, request.orgID != env.session.currentOrgID {
            // Never shown in a workspace other than the one it was bound to.
            offer = nil
            notice = "The workspace changed while that link waited. Open it again."
            return
        }
        let host = uncoveredHost()
        switch current.ask {
        case let .open(request):
            if let host {
                offer = nil
                presentations[host] = (request, env.session.currentOrgID)
                return
            }
        case let .tab(_, tab):
            if let host, hosts[host]?.isShell == true {
                offer = nil
                tabRequest = AppTabRequest(tab: tab)
                return
            }
        case .switchTo:
            break
        }
        current.host = host
        offer = current
        if host == nil, retries < 2 { retryAfterTransition(offerID, retries: retries + 1) }
    }

    /// A surface closing or opening right now: try once more when that transition ends.
    private func retryAfterTransition(_ offerID: UUID, retries: Int) {
        guard let coordinator = hosts.values.lazy.compactMap({ $0.probe.transition }).first else { return }
        _ = coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            Task { @MainActor in self?.place(offerID, retries: retries) }
        }
    }

    /// The highest surface nothing covers in its scene.
    private func uncoveredHost() -> UUID? {
        hosts.filter { $0.value.probe.uncovered }.max { $0.value.order < $1.value.order }?.key
    }

    /// A waiting offer gets another chance: a surface appeared, closed, or the member asked.
    func retryOffer() {
        guard let offer, offer.host == nil else { return }
        place(offer.id, retries: 0)
    }

    /// They chose not to review the approval waiting for sign-in.
    func dropAwaitingSignIn() {
        if awaitingSignIn != nil { pending = nil }
    }

    /// The member dismissed the waiting banner.
    func dropOffer(_ offerID: UUID) {
        if offer?.id == offerID { offer = nil }
    }

    func hostAppeared(_ id: UUID, probe: AppRoutingProbe, isShell: Bool) {
        hostOrder += 1
        hosts[id] = (probe, hostOrder, isShell)
        // Placed on the next turn, once the new surface is in its window.
        Task { @MainActor [weak self] in self?.retryOffer() }
    }

    func hostDisappeared(_ id: UUID) {
        hosts[id] = nil
        presentations[id] = nil
        if noticeState?.host == id { noticeState?.host = nil }
        if offer?.host == id {
            offer?.host = nil
            retryOffer()
        }
    }

    /// What `host` presents, only while it is for the member and workspace on screen.
    func presentation(for host: UUID) -> AppLinkRequest? {
        guard let env, let entry = presentations[host], env.session.phase == .ready,
              entry.request.userID == env.session.user?.id,
              entry.request.route.scope == .account || entry.request.orgID == env.session.currentOrgID
        else { return nil }
        return entry.request
    }

    /// `host` closed the destination it presented; a stale callback for an older request changes nothing.
    func dismissPresentation(host: UUID, requestID: UUID) {
        if presentations[host]?.request.id == requestID { presentations[host] = nil }
    }

    /// The shell selected the requested tab.
    func tabHandled() {
        tabRequest = nil
    }

    /// Resolves a workspace-less older push via a matching feed row; without a single match, opens notifications.
    private func matchFeed(_ link: String, for request: AppLinkRequest) {
        guard let env, let user = request.userID else { return }
        let ticket = Ticket(epoch: epoch, sequence: sequence)
        Task {
            let feed: MoreNotificationFeed? = try? await env.api.get("auth/me/notifications", query: ["limit": "50"])
            guard isCurrent(ticket), env.session.user?.id == user, request.origin == APIClient.originKey() else { return }
            let orgs = Set((feed?.notifications ?? [])
                .filter { $0.link == link && ($0.userID == nil || $0.userID == user) }
                .compactMap(\.organizationID))
            var next = request
            next.feedLink = nil
            if orgs.count == 1, let org = orgs.first {
                next.orgID = org
            } else {
                next.route = .settings(.notifications)
                next.orgID = nil
            }
            enqueue(next)
        }
    }

    /// Parses `raw` against the server's dashboard, reading that address again once when a cached one refuses.
    private func parse(origin: String, relative: Bool,
                       _ read: (URL?) -> Result<AppRoute, AppLinkParser.Refusal>) async -> Result<AppRoute, AppLinkParser.Refusal> {
        if relative { return read(nil) }
        let cached = dashboards[origin] != nil
        let result = read(await dashboardBase(for: origin))
        guard cached, case .failure(.otherServer) = result, origin == APIClient.originKey() else { return result }
        dashboards[origin] = nil
        return read(await dashboardBase(for: origin))
    }

    private func dashboardBase(for origin: String) async -> URL? {
        if let known = dashboards[origin] { return known }
        guard let env, let base = try? await PastedToken.linkBase(env.api), base.origin == origin, let url = base.url,
              origin == APIClient.originKey()
        else { return nil }
        dashboards[origin] = url
        return url
    }

    private static func describe(_ refusal: AppLinkParser.Refusal) -> String {
        switch refusal {
        case let .otherServer(host):
            "That link is for \(host), not the server this app is signed in to. Choose that server first; the app never switches servers from a link."
        case .unsupported:
            "The app can't open that page. Find it from the app's own menus."
        case .malformed:
            "That link is incomplete or damaged."
        }
    }
}

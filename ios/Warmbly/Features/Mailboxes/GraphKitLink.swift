import AuthenticationServices
import SwiftUI

/// `POST /emails/vendors/graphkit/link[/account]`: GraphKit's approval page. `session_id` and `mailbox_link_account` come only from newer servers.
struct GraphKitLinkStart: Decodable, Sendable {
    var url: String
    var expiresAt: Date?
    var sessionID: String?
    /// The independent account this approval links; never set for the original organization-wide link.
    var accountID: String?

    enum CodingKeys: String, CodingKey {
        case url
        case expiresAt = "expires_at"
        case sessionID = "session_id"
        case accountID = "mailbox_link_account"
    }
}

/// Links a GraphKit vendor account in the system sheet, completing only with the server's id for this approval, its account, scope and auto-add choice.
@MainActor
enum GraphKitLink {
    enum Failure: LocalizedError, Equatable {
        case cancelled
        case expired
        case declined
        case untrusted
        case unsupported
        case accountsUnsupported
        case unconfirmable
        case mismatched
        case agency
        case unavailable
        case workspaceChanged
        case notAllowed

        var errorDescription: String? {
            switch self {
            case .cancelled: "Linking was closed before GraphKit answered. Nothing changed."
            case .expired: "The GraphKit approval page expired. Start linking again."
            case .declined: "GraphKit did not finish linking. Nothing changed."
            case .untrusted: "GraphKit's answer didn't match this request, so nothing was linked. Start again."
            case .unsupported: "This server is too old to hand a GraphKit link back to the app. Ask whoever runs it to update Warmbly, then link again here. Nothing was linked."
            case .accountsUnsupported: "This server can't link another GraphKit account yet. Ask whoever runs it to update Warmbly. Nothing was linked."
            case .unconfirmable: "The sheet closed before GraphKit came back to Warmbly, and this server didn't name the new account up front, so nothing was added. Link again and let GraphKit finish."
            case .mismatched: "GraphKit's link was recorded on a different vendor account than the one shown, so Warmbly changed nothing else. Check your vendor accounts."
            case .agency: "Your agency holds this account. Only the agency's staff link it again."
            case .unavailable: "The sign-in sheet couldn't open. Try again."
            case .workspaceChanged: "You switched server, workspace or account while linking, so nothing more was done here. Start again in the workspace you want."
            case .notAllowed: "Linking a vendor needs the Manage mailboxes permission in this workspace."
            }
        }
    }

    /// Which vendor account an approval links, fixed when it starts.
    enum Target: Equatable, Sendable {
        /// A new independent account (`/link/account`); its id comes from the server's answer or GraphKit's trusted return.
        case newAccount
        /// This independent account again (`/link/account?connection_id=`).
        case account(String)
        /// This original organization-wide link again (`/link`).
        case organization(String)
    }

    /// One approval in flight, and everything it is bound to.
    struct Approval: Equatable, Sendable {
        let pageURL: URL
        /// The server's id for this approval; nil on a server that predates it.
        let sessionID: String?
        let expiresAt: Date
        /// The member and workspace that started it; every later call runs under this owner.
        let owner: WorkspaceOwner
        /// The sign-in and server it started under.
        let identity: Int
        let origin: String
        /// The associated dashboard host GraphKit returns to, when the app trusts it.
        let returnHost: String?
        /// Automatic adding as the member confirmed it before the page opened; fixed for this approval.
        let autoAdd: Bool
        /// The setting the confirmation showed for an account already linked here; nil for a new link or when it was unknown.
        let current: Bool?
        let target: Target
        /// The independent account known at start; nil for an organization-wide link or a new one an older server didn't name.
        let accountID: String?

        /// The account the confirmation showed for a relink; nil for a new link. Only that account's setting is ever changed.
        var relinkID: String? {
            switch target {
            case .newAccount: nil
            case let .account(id), let .organization(id): id
            }
        }

        var organizationID: String { owner.orgID }
        var userID: String { owner.userID }
    }

    /// What GraphKit handed back: this approval's session and, for an independent account, which one.
    struct Link: Equatable, Sendable {
        let sessionID: String
        let accountID: String?
    }

    enum Ending: Equatable {
        /// GraphKit came back to the trusted dashboard address having linked this session.
        case returned(Link)
        /// The sheet was closed with no trusted return; ask whether the member approved before completing.
        case closed(Link)
    }

    /// GraphKit's own page lives at most this long when the server names no expiry.
    private static let fallbackLifetime: TimeInterval = 30 * 60

    /// Asks the server for an approval page in the current workspace, carrying the confirmed `autoAdd`.
    /// With no `connection` it links a new independent account; otherwise it relinks exactly that one.
    static func start(_ env: AppEnvironment, autoAdd: Bool, current: Bool?, relinking connection: VendorConnection? = nil) async throws -> Approval {
        guard let owner = env.session.workspaceOwner else { throw Failure.workspaceChanged }
        guard env.session.canAct(.manageEmails) else { throw Failure.notAllowed }
        let target: Target
        if let connection {
            guard connection.isLinked, connection.agencyConnectionID == nil else { throw Failure.agency }
            if connection.graphkitAccount == true {
                guard let id = accountUUID(connection.id) else { throw Failure.untrusted }
                target = .account(id)
            } else {
                target = .organization(connection.id)
            }
        } else {
            target = .newAccount
        }
        let identity = await env.api.identity
        let origin = APIClient.originKey()
        let host = await WorkspaceOAuth.dashboardHost()
        let answer: GraphKitLinkStart
        do {
            answer = try await scoped(owner: owner, identity: identity) {
                switch target {
                case .newAccount: try await env.api.post("emails/vendors/graphkit/link/account")
                case let .account(id): try await env.api.post("emails/vendors/graphkit/link/account", query: ["connection_id": id])
                case .organization: try await env.api.post("emails/vendors/graphkit/link")
                }
            }
        } catch APIError.server(status: 404, _) where target == .newAccount {
            // A server from before independent accounts has no such route; it is never swapped for the organization-wide link.
            throw Failure.accountsUnsupported
        }
        guard origin == APIClient.originKey(), env.session.workspaceOwner == owner, await env.api.identity == identity else {
            throw Failure.workspaceChanged
        }
        guard let page = URL(string: answer.url), trustedPage(page) else { throw Failure.untrusted }
        // A malformed id from the server is treated as none; the return then has to carry it.
        let session = answer.sessionID.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { validSessionID($0) ? $0 : nil }
        let named: String?
        if let raw = answer.accountID {
            guard let id = accountUUID(raw) else { throw Failure.untrusted }
            named = id
        } else {
            named = nil
        }
        let account: String?
        switch target {
        case .organization:
            guard named == nil else { throw Failure.untrusted }
            account = nil
        case let .account(id):
            guard named == nil || named == id else { throw Failure.untrusted }
            account = id
        case .newAccount:
            account = named
        }
        // Without a trusted return or an id of its own, nothing could complete the approval here.
        guard host != nil || session != nil else { throw Failure.unsupported }
        // A new account an older server didn't name can only be learned from the trusted return.
        if target == .newAccount, account == nil, host == nil { throw Failure.unsupported }
        let expiry = answer.expiresAt.map { min($0, .now.addingTimeInterval(fallbackLifetime)) } ?? .now.addingTimeInterval(fallbackLifetime)
        return Approval(pageURL: page, sessionID: session, expiresAt: expiry, owner: owner, identity: identity,
                        origin: origin, returnHost: host, autoAdd: autoAdd, current: current, target: target, accountID: account)
    }

    /// Shows GraphKit's page until it returns, the member closes it, or it expires.
    static func approve(_ approval: Approval) async throws -> Ending {
        guard approval.expiresAt > .now else { throw Failure.expired }
        let callback: ASWebAuthenticationSession.Callback = approval.returnHost.map { .https(host: $0, path: "/app/emails") }
            // Nothing returns to this; the member closes the sheet once GraphKit says it is done.
            ?? .customScheme("warmbly")
        let ending: SystemAuthSheet.Ending
        do {
            ending = try await SystemAuthSheet.shared.present(approval.pageURL, callback: callback, until: approval.expiresAt)
        } catch SystemAuthSheet.Failure.unavailable {
            throw Failure.unavailable
        } catch is CancellationError {
            // The screen that asked is gone, so the member is not asked whether they approved.
            throw Failure.cancelled
        } catch let failure as SystemAuthSheet.Failure {
            throw failure
        } catch {
            throw Failure.unavailable
        }
        switch ending {
        case let .returned(url):
            return .returned(try link(in: url, for: approval))
        case .closed:
            // A closed sheet may still have been approved; only the server's own id can be checked.
            guard let id = approval.sessionID else { throw Failure.cancelled }
            // A new account the server didn't name is only learned from the return, so it is never guessed.
            if approval.target == .newAccount, approval.accountID == nil { throw Failure.unconfirmable }
            return .closed(Link(sessionID: id, accountID: approval.accountID))
        case .expired:
            throw Failure.expired
        case .empty:
            throw Failure.untrusted
        }
    }

    /// Records the link with the approval's account and `auto_add`; the server applies it only on create (relinks keep it, old servers start on).
    static func complete(_ link: Link, for approval: Approval, env: AppEnvironment) async throws -> VendorConnection {
        guard validSessionID(link.sessionID), approval.sessionID == nil || approval.sessionID == link.sessionID else { throw Failure.untrusted }
        try requireAccount(link, approval)
        guard approval.expiresAt > .now else { throw Failure.expired }
        try await requireBound(approval, env)
        await env.session.refreshMembership()
        try await requireBound(approval, env)
        guard env.session.canAct(.manageEmails) else { throw Failure.notAllowed }
        struct Body: Encodable {
            var sessionID: String
            var accountID: String?
            var autoAdd: Bool
            enum CodingKeys: String, CodingKey {
                case sessionID = "session_id"
                case accountID = "mailbox_link_account"
                case autoAdd = "auto_add"
            }
        }
        let body = Body(sessionID: link.sessionID, accountID: link.accountID, autoAdd: approval.autoAdd)
        let conn: VendorConnection = try await scoped(owner: approval.owner, identity: approval.identity) {
            try await env.api.post("emails/vendors/graphkit/link/complete", body: body)
        }
        try await requireBound(approval, env)
        // Nothing, automatic adding included, is applied to an account other than the one this approval named.
        try requireLanded(conn, link, approval)
        return conn
    }

    /// Aligns auto-add with the approval via guarded `PUT /emails/vendors/:id/auto-add`, only when the server differs or doesn't say.
    static func applyAutoAdd(to connection: VendorConnection, for approval: Approval, env: AppEnvironment) async throws -> VendorConnection {
        if connection.autoAdd == approval.autoAdd { return connection }
        // `complete` already refused any other account; this keeps a stale caller from editing one.
        if let expected = approval.relinkID, !sameAccount(connection.id, expected) { return connection }
        try await requireBound(approval, env)
        guard env.session.canAct(.manageEmails) else { throw Failure.notAllowed }
        struct Body: Encodable { var enabled: Bool }
        let updated: VendorConnection = try await scoped(owner: approval.owner, identity: approval.identity) {
            try await env.api.put("emails/vendors/\(connection.id)/auto-add", body: Body(enabled: approval.autoAdd))
        }
        try await requireBound(approval, env)
        return updated
    }

    /// Said after a link whose automatic adding ended up other than the member chose without an error; nil when it matches.
    static func autoAddNote(_ connection: VendorConnection, for approval: Approval) -> String? {
        if connection.autoAdd == approval.autoAdd { return nil }
        guard let actual = connection.autoAdd else {
            return "Linked. Warmbly couldn't confirm whether new mailboxes are added automatically; check it on the vendor account."
        }
        return "Linked, but adding new mailboxes automatically is still \(actual ? "on" : "off"). Change it on the vendor account."
    }

    /// What to tell the member when linking worked but automatic adding could not be set.
    static func autoAddFailure(_ wanted: Bool, actual: Bool?, error: Error) -> String {
        let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        guard let actual else {
            return "The workspace is linked, but Warmbly couldn't confirm that adding new mailboxes automatically is \(wanted ? "on" : "off"). Check it on the vendor account. \(reason)"
        }
        return "The workspace is linked, but adding new mailboxes automatically is still \(actual ? "on" : "off") instead of \(wanted ? "on" : "off"). \(reason)"
    }

    // MARK: - Binding

    /// The approval's server, sign-in, member and workspace are still the ones on screen.
    static func isBound(_ approval: Approval, _ env: AppEnvironment) async -> Bool {
        guard approval.origin == APIClient.originKey(), env.session.workspaceOwner == approval.owner else { return false }
        return await env.api.identity == approval.identity
    }

    private static func requireBound(_ approval: Approval, _ env: AppEnvironment) async throws {
        guard await isBound(approval, env) else { throw Failure.workspaceChanged }
    }

    /// Runs one request fenced to the owner and sign-in; a scope change answers as `workspaceChanged`.
    private static func scoped<T: Sendable>(owner: WorkspaceOwner, identity: Int, _ work: () async throws -> T) async throws -> T {
        do {
            return try await WorkspaceContext.$owner.withValue(owner) {
                try await WorkspaceContext.$identity.withValue(identity) { try await work() }
            }
        } catch is RequestScopeError {
            throw Failure.workspaceChanged
        }
    }

    // MARK: - Validation

    private static func trustedPage(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), url.host() != nil, url.user == nil, url.password == nil else { return false }
        #if DEBUG
        // The development simulator serves its stand-in page from a local backend.
        if scheme == "http", ["localhost", "127.0.0.1"].contains(url.host()?.lowercased() ?? "") { return true }
        #endif
        return scheme == "https"
    }

    /// GraphKit's link session ids, as the server accepts them (`mls_`, at most 100 characters).
    private static func validSessionID(_ id: String) -> Bool {
        guard id.hasPrefix("mls_"), id.count > 4, id.count <= 100 else { return false }
        return id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
    }

    /// Independent account ids are UUIDs; normalized so the start, return, body and answer compare as one.
    private static func accountUUID(_ raw: String) -> String? {
        UUID(uuidString: raw.trimmingCharacters(in: .whitespaces))?.uuidString.lowercased()
    }

    private static func sameAccount(_ lhs: String, _ rhs: String) -> Bool {
        (accountUUID(lhs) ?? lhs) == (accountUUID(rhs) ?? rhs)
    }

    /// The link names exactly the account its approval targets: none for the organization-wide link, the known one otherwise.
    private static func requireAccount(_ link: Link, _ approval: Approval) throws {
        switch approval.target {
        case .organization:
            guard link.accountID == nil else { throw Failure.untrusted }
        case .account, .newAccount:
            guard let account = link.accountID, approval.accountID == nil || approval.accountID == account else { throw Failure.untrusted }
        }
    }

    /// The server recorded the link on the account this approval named, of the same kind, and not an agency's.
    private static func requireLanded(_ conn: VendorConnection, _ link: Link, _ approval: Approval) throws {
        guard conn.isLinked, conn.agencyConnectionID == nil else { throw Failure.mismatched }
        switch approval.target {
        case let .organization(id):
            guard conn.graphkitAccount != true, sameAccount(conn.id, id) else { throw Failure.mismatched }
        case .account, .newAccount:
            guard conn.graphkitAccount == true, let account = link.accountID, sameAccount(conn.id, account) else { throw Failure.mismatched }
        }
    }

    /// Reads the return on the associated dashboard: the exact address, this approval's session and account, and `linked`.
    private static func link(in url: URL, for approval: Approval) throws -> Link {
        guard let host = approval.returnHost,
              url.scheme?.lowercased() == "https",
              url.host()?.lowercased() == host.lowercased(),
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              url.fragment == nil,
              ["/app/emails", "/app/emails/"].contains(url.path()),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { throw Failure.untrusted }
        let named = items.filter { $0.name == "mailbox_link_session" }
        guard named.count == 1, let id = named[0].value, validSessionID(id) else { throw Failure.untrusted }
        // A newer server named this approval's session up front; the return must be that one.
        if let expected = approval.sessionID, expected != id { throw Failure.untrusted }
        let statuses = items.filter { $0.name == "status" }
        guard statuses.count == 1 else { throw Failure.untrusted }
        guard statuses[0].value == "linked" else { throw Failure.declined }
        let accounts = items.filter { $0.name == "mailbox_link_account" }
        guard accounts.count <= 1 else { throw Failure.untrusted }
        var returned: String?
        if let raw = accounts.first {
            guard let value = raw.value, let account = accountUUID(value) else { throw Failure.untrusted }
            returned = account
        }
        // An account named at start must come back unchanged; the organization-wide link names none.
        if let expected = approval.accountID, let returned, returned != expected { throw Failure.untrusted }
        let result = Link(sessionID: id, accountID: returned ?? approval.accountID)
        try requireAccount(result, approval)
        return result
    }
}

/// Says what linking does before any page opens, and takes the automatic-adding choice the link carries.
struct GraphKitLinkConfirmSheet: View {
    let vendor: String
    @Binding var autoAdd: Bool
    /// The setting the account already linked here has; nil for a first link or when the server didn't say.
    var current: Bool? = nil
    /// An account is already linked here, so this is a relink that keeps its own setting.
    var relink = false
    let proceed: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("\(vendor) opens in a secure sign-in sheet. Pick your workspace there and approve Warmbly.", systemImage: "lock.shield")
                    Label("Its mailboxes connect through Google and Microsoft authorization. No passwords are shared.", systemImage: "key.slash")
                    Label("Mailboxes already in that workspace are imported only when you pick them on the next screen.", systemImage: "checklist")
                }
                .font(.subheadline)
                Section {
                    Toggle(isOn: $autoAdd) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Add new mailboxes automatically")
                            Text("Mailboxes created in the linked workspace later are imported as they appear, with this workspace's default settings, and count toward its mailbox allowance.")
                                .font(.footnote)
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle("Link \(vendor)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Continue") { proceed() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// A first link is created with this choice; a relink keeps the account's own, changed afterwards when it differs.
    private var footer: String {
        if let current {
            let base = "It is \(current ? "on" : "off") for this account now, and relinking keeps it."
            return current == autoAdd
                ? base
                : base + " Warmbly then turns it \(autoAdd ? "on" : "off") once the link completes. You can change it later on the vendor account."
        }
        if relink {
            return "This server didn't say whether it is on for this account now, and relinking keeps the account's own setting. Warmbly then sets it \(autoAdd ? "on" : "off") once the link completes, only if the same account is relinked."
        }
        return autoAdd
            ? "The new link is created with this on. You can turn it off later on the vendor account."
            : "The new link is created with this off. A server older than this app ignores the choice and starts the link with it on; Warmbly then turns it off right away, so a mailbox created in that moment could still be added. You can change it later on the vendor account."
    }
}

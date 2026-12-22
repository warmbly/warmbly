import AuthenticationServices
import Foundation
import SwiftUI
import UIKit

/// Links or unlinks the workspace's own GraphKit workspace (seats billed by GraphKit, `social_mode_conflict` if Warmbly bills them); needs manage_emails and manage_billing.
struct SocialLinkSection: View {
    @Environment(AppEnvironment.self) private var env
    let status: WorkspaceDocument
    let reload: () -> Void
    @State private var action = WorkspaceAction()
    /// An approval whose sheet closed with no trusted return; finished only with the server's own session id.
    @State private var unconfirmed: SocialLink.Approval?

    private var mode: String { status.text("mode") }
    private var workspaceName: String { status.object("linked_workspace").text("name", "your GraphKit workspace") }
    private var allowed: Bool { env.session.canAct(.manageEmails) && env.session.canAct(.manageBilling) }

    var body: some View {
        Section {
            if mode == "linked" {
                WorkspaceRow("Linked to \(workspaceName)", "Seats are billed by your GraphKit plan, never by Warmbly.", symbol: "link")
                WorkspaceFacts(record: status, keys: ["linked_at"])
                if allowed {
                    WorkspaceButton("Unlink GraphKit", destructive: true,
                                    confirmation: "Unlink \(workspaceName)? Its social accounts leave this workspace and stop running here. They stay in GraphKit.") {
                        try await unlink()
                    }
                }
            } else if mode == "managed" && status.int("accounts") > 0 {
                WorkspaceRow("Use your own GraphKit workspace", "Unavailable while this workspace has accounts billed by Warmbly.", symbol: "link")
            } else {
                WorkspaceRow("Use your own GraphKit workspace",
                             "Already pay for social accounts in GraphKit? Link the workspace and run them here with nothing charged by Warmbly.",
                             symbol: "link")
                if allowed {
                    Button("Link GraphKit", systemImage: "arrow.up.forward.app") { link() }
                    if let unconfirmed, unconfirmed.owner == env.session.workspaceOwner {
                        Text("Approved it in GraphKit? Finish here before the approval page expires at \(unconfirmed.expiresAt.formatted(date: .omitted, time: .shortened)).")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("I approved it, finish linking") { finish(unconfirmed) }
                        Button("Discard", role: .cancel) { self.unconfirmed = nil }
                    }
                }
            }
            if !allowed {
                Text("Linking needs the Manage emails and Manage billing permissions.").font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("GraphKit workspace")
        } footer: {
            if mode != "linked" && allowed {
                Text("GraphKit asks you to approve in a secure sign-in sheet. Nothing is bought or charged by Warmbly.")
            }
        }
        .workspaceAction(action)
        .onChange(of: env.session.workspaceOwner) { unconfirmed = nil; action.abandon() }
        .task(id: unconfirmed?.expiresAt) {
            // A waiting approval is dropped when its page expires; GraphKit would refuse it anyway.
            guard let expiry = unconfirmed?.expiresAt else { return }
            try? await Task.sleep(for: .seconds(max(expiry.timeIntervalSinceNow, 0)))
            guard !Task.isCancelled, unconfirmed?.expiresAt == expiry else { return }
            unconfirmed = nil
            action.notice = SocialLink.Failure.expired.errorDescription
        }
    }

    /// Unlinks only a workspace the server still reports as linked, for a member still allowed to.
    private func unlink() async throws {
        guard allowed else { throw SocialLink.Failure.notAllowed }
        let current: WorkspaceDocument = try await env.api.get("social/status")
        guard current.text("mode") == "linked" else {
            reload()
            throw WorkspaceIssue("This workspace is no longer linked to GraphKit. Nothing changed.")
        }
        guard allowed else { throw SocialLink.Failure.notAllowed }
        try await env.api.change(.delete, "social/link")
        reload()
    }

    private func link() {
        guard let owner = env.session.workspaceOwner else { return }
        unconfirmed = nil
        action.run({
            let approval = try await SocialLink.start(env)
            switch try await SocialLink.approve(approval) {
            case .returned(let session):
                try await complete(session, approval)
            case .closed:
                guard await SocialLink.isBound(approval, env) else { throw SocialLink.Failure.workspaceChanged }
                unconfirmed = approval
            }
        }, in: owner.orgID)
    }

    private func finish(_ approval: SocialLink.Approval) {
        guard let session = approval.sessionID else { unconfirmed = nil; return }
        action.run({
            try await complete(session, approval)
            unconfirmed = nil
        }, in: approval.owner.orgID)
    }

    private func complete(_ session: String, _ approval: SocialLink.Approval) async throws {
        let answer = try await SocialLink.complete(session, for: approval, env: env)
        reload()
        action.notice = answer.text("mode") == "linked"
            ? "Linked to \(answer.object("linked_workspace").text("name", "your GraphKit workspace"))."
            : SocialLink.Failure.declined.errorDescription
    }
}

/// GraphKit's link approval in the system sign-in sheet; completion uses only the server-issued session id, never one read from a return page.
@MainActor
enum SocialLink {
    enum Failure: LocalizedError, Equatable {
        case cancelled, expired, declined, untrusted, unsupported, unavailable, workspaceChanged, notAllowed

        var errorDescription: String? {
            switch self {
            case .cancelled: "Linking was closed before GraphKit answered. Nothing changed."
            case .expired: "The GraphKit approval page expired. Start linking again."
            case .declined: "GraphKit did not finish linking. Nothing changed."
            case .untrusted: "GraphKit's answer didn't match this request, so nothing was linked. Start again."
            case .unsupported: "This server is too old to hand a GraphKit link back to the app. Ask whoever runs it to update Warmbly, then link again here. Nothing was linked."
            case .unavailable: "The sign-in sheet couldn't open. Try again."
            case .workspaceChanged: "You switched server, workspace or account while linking, so nothing more was done here. Start again in the workspace you want."
            case .notAllowed: "Linking needs the Manage emails and Manage billing permissions in this workspace."
            }
        }
    }

    /// One approval in flight and everything it is bound to.
    struct Approval: Equatable, Sendable {
        let pageURL: URL
        /// The server's id for this approval; nil on a server that predates `session_id`.
        let sessionID: String?
        let expiresAt: Date
        let owner: WorkspaceOwner
        let identity: Int
        let origin: String
        /// The associated dashboard host GraphKit returns to, when the app trusts it.
        let returnHost: String?
    }

    enum Ending: Equatable {
        case returned(String)
        case closed
    }

    private static let returnPath = "/app/settings/social"
    /// GraphKit's page lives at most this long when the server names no expiry.
    private static let fallbackLifetime: TimeInterval = 30 * 60

    static func start(_ env: AppEnvironment) async throws -> Approval {
        guard let owner = env.session.workspaceOwner else { throw Failure.workspaceChanged }
        guard env.session.canAct(.manageEmails), env.session.canAct(.manageBilling) else { throw Failure.notAllowed }
        let identity = await env.api.identity
        let origin = APIClient.originKey()
        let host = await WorkspaceOAuth.dashboardHost()
        let answer = try await scoped(owner: owner, identity: identity) {
            try await env.api.change(.post, "social/link").record
        }
        guard origin == APIClient.originKey(), env.session.workspaceOwner == owner, await env.api.identity == identity else {
            throw Failure.workspaceChanged
        }
        guard let page = URL(string: answer.text("url")), trustedPage(page) else { throw Failure.untrusted }
        // A server that names a session must name a well-formed one; an older server names none.
        var session: String?
        if case .string(let raw)? = answer["session_id"], !raw.isEmpty {
            guard validSessionID(raw) else { throw Failure.untrusted }
            session = raw
        } else if let value = answer["session_id"], value != .null, value != .string("") {
            throw Failure.untrusted
        }
        guard host != nil || session != nil else { throw Failure.unsupported }
        let ceiling = Date.now.addingTimeInterval(fallbackLifetime)
        let expiry = parseDate(answer.text("expires_at")).map { min($0, ceiling) } ?? ceiling
        guard expiry > .now else { throw Failure.expired }
        return Approval(pageURL: page, sessionID: session, expiresAt: expiry, owner: owner, identity: identity,
                        origin: origin, returnHost: host)
    }

    /// Shows GraphKit's page until it returns, the member closes it, or it expires.
    static func approve(_ approval: Approval) async throws -> Ending {
        guard approval.expiresAt > .now else { throw Failure.expired }
        let callback: ASWebAuthenticationSession.Callback = approval.returnHost.map { .https(host: $0, path: returnPath) }
            // Nothing returns to this; the member closes the sheet once GraphKit says it is done.
            ?? .customScheme("warmbly-social-link")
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
            return .returned(try sessionID(in: url, for: approval))
        case .closed:
            // A closed sheet may still have been approved; only the server's own id can be completed.
            guard approval.sessionID != nil else { throw Failure.cancelled }
            return .closed
        case .expired:
            throw Failure.expired
        case .empty:
            throw Failure.untrusted
        }
    }

    /// Completes the link after checking the member is still where they started and may still do it.
    static func complete(_ sessionID: String, for approval: Approval, env: AppEnvironment) async throws -> WorkspaceDocument {
        guard validSessionID(sessionID), approval.sessionID == nil || approval.sessionID == sessionID else { throw Failure.untrusted }
        guard approval.expiresAt > .now else { throw Failure.expired }
        try await requireBound(approval, env)
        await env.session.refreshMembership()
        try await requireBound(approval, env)
        guard env.session.canAct(.manageEmails), env.session.canAct(.manageBilling) else { throw Failure.notAllowed }
        let answer = try await scoped(owner: approval.owner, identity: approval.identity) {
            try await env.api.change(.post, "social/link/\(sessionID)/complete").record
        }
        try await requireBound(approval, env)
        return answer
    }

    static func isBound(_ approval: Approval, _ env: AppEnvironment) async -> Bool {
        guard approval.origin == APIClient.originKey(), env.session.workspaceOwner == approval.owner else { return false }
        return await env.api.identity == approval.identity
    }

    private static func requireBound(_ approval: Approval, _ env: AppEnvironment) async throws {
        guard await isBound(approval, env) else { throw Failure.workspaceChanged }
    }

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
        guard let scheme = url.scheme?.lowercased(), let host = url.host(), !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        #if DEBUG
        // The development sandbox serves its stand-in page from a local backend.
        if scheme == "http", ["localhost", "127.0.0.1"].contains(host.lowercased()) { return true }
        #endif
        return scheme == "https"
    }

    /// GraphKit's social link session ids as the server accepts them (`sls_`, at most 100 characters), and one safe path segment.
    static func validSessionID(_ id: String) -> Bool {
        guard id.hasPrefix("sls_"), id.count > 4, id.count <= 100 else { return false }
        return id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
    }

    /// Reads the return on the associated dashboard: the exact address, this approval's session, and `linked` when stated.
    private static func sessionID(in url: URL, for approval: Approval) throws -> String {
        guard let host = approval.returnHost,
              url.scheme?.lowercased() == "https",
              url.host()?.lowercased() == host.lowercased(),
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              url.fragment == nil,
              [returnPath, returnPath + "/"].contains(url.path()),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { throw Failure.untrusted }
        // A parameter named twice is conflicting, whichever copy a reader would take.
        guard Set(items.map(\.name)).count == items.count else { throw Failure.untrusted }
        guard let id = items.first(where: { $0.name == "link_session" })?.value, validSessionID(id) else { throw Failure.untrusted }
        if let expected = approval.sessionID, expected != id { throw Failure.untrusted }
        if let status = items.first(where: { $0.name == "status" }) {
            guard status.value == "linked" else { throw status.value == "expired" ? Failure.expired : Failure.declined }
        }
        guard approval.expiresAt > .now else { throw Failure.expired }
        return id
    }

    private static func parseDate(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        if let date = try? Date(raw, strategy: .iso8601) { return date }
        return try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}

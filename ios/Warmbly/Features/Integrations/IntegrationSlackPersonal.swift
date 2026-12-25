import SwiftUI

/// Reads a Slack link code as the server accepts it: a bare 43-character base64url code, or this server's own `/slack/link?code=` address.
@MainActor
enum IntegrationSlackLinkCode {
    /// The base64url length of the server's 32-byte code (`linkCodeLen`).
    nonisolated static let length = 43

    enum Failure: Error, Equatable {
        case unreadable
        case otherServer(String)
    }

    /// A bare code exactly as `slackapp.validCode` accepts it, or nil.
    nonisolated static func bare(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count == length,
              text.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") })
        else { return nil }
        return text
    }

    /// Whether the text needs the server's dashboard address to be read.
    nonisolated static func looksLikeLink(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.contains("://") || text.hasPrefix("/")
    }

    /// A code from a bare code or a Slack link on this server's dashboard; any other address or path is refused.
    static func parse(_ raw: String, dashboard: URL?) -> Result<String, Failure> {
        if let code = bare(raw) { return .success(code) }
        guard looksLikeLink(raw) else { return .failure(.unreadable) }
        switch AppLinkParser.parse(raw, dashboard: dashboard) {
        case let .success(.slackLink(code)):
            guard let code = bare(code) else { return .failure(.unreadable) }
            return .success(code)
        case let .failure(.otherServer(host)):
            return .failure(.otherServer(host))
        default:
            return .failure(.unreadable)
        }
    }
}

/// The signed-in member's own link in the open workspace, as last reviewed on screen.
struct IntegrationSlackLinkRef: Equatable, Sendable {
    let id: String
    let slackUserID: String
    let slackTeamID: String
    let dm: Bool
    let userID: String
    let orgID: String

    init?(_ link: WorkspaceDocument, userID: String?, orgID: String?) {
        guard !link.recordID.isEmpty, let userID, let orgID else { return nil }
        // A link for another member or workspace is never treated as this member's.
        if !link.text("user_id").isEmpty, link.text("user_id") != userID { return nil }
        if !link.text("organization_id").isEmpty, link.text("organization_id") != orgID { return nil }
        id = link.recordID
        slackUserID = link.text("slack_user_id")
        slackTeamID = link.text("slack_team_id")
        dm = link.flag("dm_notifications")
        self.userID = userID
        self.orgID = orgID
    }

    /// The same link, unchanged since it was reviewed.
    func same(_ other: IntegrationSlackLinkRef?) -> Bool {
        guard let other else { return false }
        return id == other.id && slackUserID == other.slackUserID && slackTeamID == other.slackTeamID
            && userID == other.userID && orgID == other.orgID
    }
}

/// The member's own Slack link: status, DMs and unlinking, all scoped to the open workspace and checked live before each write.
struct IntegrationSlackMyLinkSection: View {
    @Environment(AppEnvironment.self) private var env
    let status: WorkspaceDocument
    @State private var action = WorkspaceAction()
    @State private var asked: WorkspaceAsk<IntegrationSlackLinkRef>?
    /// The DM value being saved, for the link it was chosen on.
    @State private var savingDM: (id: String, on: Bool)?

    private var mine: WorkspaceDocument { status.object("my_link") }
    private var ref: IntegrationSlackLinkRef? {
        IntegrationSlackLinkRef(mine, userID: env.session.user?.id, orgID: env.session.currentOrgID)
    }
    /// `PATCH`/`DELETE /integrations/slack/link` are refused for restricted members and in a paused workspace.
    private var writable: Bool { !env.session.restricted && env.session.workspaceWritable }
    private var connectionName: String {
        let connection = status.object("connection")
        return connection.text("external_account_name", connection.text("label"))
    }

    var body: some View {
        Section {
            if let ref {
                linked(ref)
            } else {
                unlinked
            }
        } header: {
            Text("Your Slack account")
        } footer: {
            if ref != nil {
                Text("Notifications as DMs sends you the alerts you keep on in Notifications, when Slack is one of their delivery channels there. Only your own link changes here.")
            }
        }
        .workspaceAction(action)
        .confirmationDialog(asked?.message ?? "Unlink your Slack account?", isPresented: Binding(
            get: { asked != nil },
            set: { if !$0 { asked = nil } }
        ), titleVisibility: .visible, presenting: asked) { ask in
            Button("Unlink", role: .destructive) { confirmUnlink(ask) }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: env.session.currentOrgID) { asked = nil; savingDM = nil }
        .onChange(of: env.session.user?.id) { asked = nil; savingDM = nil }
        .onChange(of: env.session.shellIdentity) { asked = nil }
    }

    @ViewBuilder private func linked(_ ref: IntegrationSlackLinkRef) -> some View {
        WorkspaceRow("Linked", linkSummary(ref), symbol: "link.circle.fill", color: WTheme.positive)
        Toggle("Notifications as DMs", isOn: Binding(
            get: { savingDM?.id == ref.id ? savingDM?.on ?? ref.dm : ref.dm },
            set: { setDM(ref, $0) }
        ))
        .disabled(!writable || action.busy)
        Button("Unlink my Slack account", systemImage: "link.badge.plus", role: .destructive) {
            asked = WorkspaceAsk(ref, message: unlinkMessage, session: env.session)
        }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .disabled(!writable || action.busy)
        if !writable {
            Text(env.session.restricted
                 ? "Your access in this workspace is limited, so your Slack link can't be changed here."
                 : "This workspace is paused by its reseller, so your Slack link can't be changed until it is active again.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if !status.flag("interactive_configured") {
            Text("The assistant needs the server operator to finish the Slack app setup, so it won't answer you in Slack yet.")
                .font(.footnote).foregroundStyle(.secondary)
        } else if status.object("settings").flag("assistant_disabled") {
            Text("The assistant is turned off for this Slack workspace, so it won't answer you until a member who manages settings turns it on.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var unlinked: some View {
        if !status.flag("app_configured") {
            Text("Slack isn't set up on this Warmbly server yet, so there's nothing to link.")
                .font(.footnote).foregroundStyle(.secondary)
        } else if !status.flag("interactive_configured") {
            Text("Linking needs the server operator to finish the Slack app setup first.")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            Text("Mention @Warmbly or message it in Slack, and it sends you a link. Linking lets the assistant answer you in Slack as yourself, with your permissions, and lets you get notifications as DMs.")
                .font(.footnote).foregroundStyle(.secondary)
            NavigationLink("Link with a code") { IntegrationSlackLinkView() }
        }
    }

    private func linkSummary(_ ref: IntegrationSlackLinkRef) -> String {
        var parts: [String] = []
        if !connectionName.isEmpty { parts.append(connectionName) }
        if !ref.slackUserID.isEmpty { parts.append("Slack member \(ref.slackUserID)") }
        if let since = Self.date(mine.text("created_at")) {
            parts.append("since \(since.formatted(date: .abbreviated, time: .omitted))")
        }
        return parts.joined(separator: " · ")
    }

    private var unlinkMessage: String {
        let open = env.session.currentOrg.flatMap { $0.id == env.session.currentOrgID && !$0.name.isEmpty ? $0.name : nil }
        let workspace = open ?? "this workspace"
        return "Unlink your Slack account from \(workspace)? The assistant stops answering you in Slack and DMs stop until you link again. Links in other workspaces stay."
    }

    // MARK: Writes

    /// The link as the server holds it now, for this member and workspace.
    private static func liveLink(_ api: APIClient, userID: String, orgID: String) async throws -> IntegrationSlackLinkRef? {
        let fresh: WorkspaceValue = try await api.get("integrations/slack/status")
        return IntegrationSlackLinkRef(fresh.record.object("my_link"), userID: userID, orgID: orgID)
    }

    private static let changed = WorkspaceIssue("Your Slack link changed since this screen loaded, so nothing was changed. Check it below, then try again.")

    private func inScope(_ ref: IntegrationSlackLinkRef) -> Bool {
        env.session.user?.id == ref.userID && env.session.currentOrgID == ref.orgID && !env.session.isSwitchingOrganization
    }

    private func setDM(_ ref: IntegrationSlackLinkRef, _ on: Bool) {
        guard writable, !action.busy, on != ref.dm, inScope(ref) else { return }
        let api = env.api
        action.run({
            savingDM = (ref.id, on)
            defer { if savingDM?.id == ref.id { savingDM = nil } }
            do {
                let live = try await Self.liveLink(api, userID: ref.userID, orgID: ref.orgID)
                guard inScope(ref) else { throw RequestScopeError.workspaceChanged }
                guard let live, live.same(ref) else { throw Self.changed }
                if live.dm == on {
                    action.notice = on ? "Notifications already arrive as Slack DMs." : "Slack DMs were already off."
                    return
                }
                let answer = try await api.change(.patch, "integrations/slack/link", ["dm_notifications": .bool(on)]).record
                guard inScope(ref) else { throw RequestScopeError.workspaceChanged }
                guard answer.recordID == ref.id else { throw Self.changed }
                action.notice = answer.flag("dm_notifications")
                    ? "Your notifications will also arrive as Slack DMs."
                    : "Slack DMs are off. Channel notifications are unchanged."
            } catch {
                // The toggle shows what the server holds before anyone tries again.
                NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
                throw error
            }
        }, in: ref.orgID)
    }

    private func confirmUnlink(_ ask: WorkspaceAsk<IntegrationSlackLinkRef>) {
        asked = nil
        let ref = ask.value
        guard ask.current(env.session), inScope(ref) else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        guard writable else { return }
        let api = env.api
        action.run({
            let live = try await Self.liveLink(api, userID: ref.userID, orgID: ref.orgID)
            guard inScope(ref) else { throw RequestScopeError.workspaceChanged }
            guard let live else {
                action.notice = "Your Slack account was already unlinked from this workspace."
                return
            }
            // A newer link is never removed on the strength of a review of an older one.
            guard live.same(ref) else { throw Self.changed }
            do {
                _ = try await api.change(.delete, "integrations/slack/link")
            } catch let failure where Self.uncertain(failure) {
                // The answer was lost: read what happened instead of sending the delete again.
                let after: IntegrationSlackLinkRef?
                do {
                    after = try await Self.liveLink(api, userID: ref.userID, orgID: ref.orgID)
                } catch {
                    throw WorkspaceIssue("Warmbly didn't answer, so it isn't clear whether your Slack account was unlinked. Pull to refresh to check before trying again.")
                }
                guard inScope(ref) else { throw RequestScopeError.workspaceChanged }
                if after == nil {
                    action.notice = "Your Slack account is unlinked."
                    return
                }
                throw WorkspaceIssue("Warmbly didn't confirm the unlink, and your Slack account is still linked. Try again when you're back online.")
            }
            guard inScope(ref) else { throw RequestScopeError.workspaceChanged }
            action.notice = "Your Slack account is unlinked. The assistant won't answer you in Slack until you link again."
        }, in: ref.orgID)
    }

    /// An outage or timeout after the request may have gone out.
    static func uncertain(_ error: Error) -> Bool {
        switch error {
        case let failure as APIError:
            switch failure {
            case .network: return true
            case .server(let status, _): return status >= 500 || status == 408
            default: return false
            }
        case is URLError:
            return true
        default:
            return false
        }
    }

    nonisolated static func date(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }
}

/// The member's own Slack link, for members whose role can't open Warmbly for Slack. Reads only their own status.
struct IntegrationSlackPersonalView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        if env.session.restricted {
            List {
                Section {
                    Label("Your access in this workspace is limited to specific campaigns and mailboxes, so Slack linking isn't available here. Open a workspace where you have full access, or ask an admin.",
                          systemImage: "lock")
                        .foregroundStyle(.secondary)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Your Slack account")
            .navigationBarTitleDisplayMode(.inline)
        } else if env.session.workspaceOwner == nil {
            List {
                Section { Text("Open a workspace to see your Slack link there.").foregroundStyle(.secondary) }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Your Slack account")
            .navigationBarTitleDisplayMode(.inline)
        } else {
            WorkspaceScreen("Your Slack account", .init("integrations/slack/status", key: "links")) { page, _ in
                IntegrationSlackMyLinkSection(status: page.root)
                Section {
                    Text("Your link is to this workspace only. Warmbly for Slack, its channels and other members' links are managed by members who manage settings.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if IntegrationAccess.canRead(env.session) {
                        NavigationLink("Open Warmbly for Slack") { IntegrationSlackView() }
                    }
                }
            }
        }
    }
}

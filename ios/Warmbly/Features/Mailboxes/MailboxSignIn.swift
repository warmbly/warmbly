import Foundation
import SwiftUI
import UIKit

/// Per-mailbox provider sign-in; a first connect returns on `warmbly://email-oauth`, a reconnect via `WorkspaceOAuth`.
@MainActor
enum MailboxSignIn {
    /// Connects a new Google or Microsoft mailbox with the provider's own sign-in.
    static func connect(_ api: APIClient, provider: MailboxOAuthProvider, loginHint: String? = nil) async throws -> EmailAccount {
        let hint = loginHint?.trimmingCharacters(in: .whitespaces)
        let start: MailboxOAuthStart = try await api.post(
            "emails/onboarding/oauth/start",
            body: MailboxOAuthStartBody(provider: provider.rawValue, loginHint: hint?.isEmpty == false ? hint : nil)
        )
        guard let url = URL(string: start.url) else { throw WorkspaceOAuth.Failure.unavailable }
        let code = try await WorkspaceOAuth.authorizeNewMailbox(url: url, state: start.state)
        return try await api.post("emails/onboarding/oauth/finish", body: MailboxOAuthFinishBody(code: code, state: start.state))
    }

    /// Renews an existing Google or Microsoft mailbox's sign-in in place.
    static func reconnect(_ api: APIClient, accountID: String) async throws -> EmailAccount {
        // Decided first so a server the app can't return from mints no state.
        let via = try await WorkspaceOAuth.prepareReturn()
        let start: MailboxOAuthStart = try await api.post("emails/onboarding/oauth/reauth/\(accountID)", query: via.query)
        guard let url = URL(string: start.url) else { throw WorkspaceOAuth.Failure.unavailable }
        let code = try await WorkspaceOAuth.authorize(url: url, state: start.state, source: "mailbox", via: via)
        return try await api.post("emails/onboarding/oauth/finish", body: MailboxOAuthFinishBody(code: code, state: start.state))
    }

    /// What to tell the member, with the server's refusal codes turned into a next step.
    static func message(_ error: Error, provider: MailboxOAuthProvider? = nil) -> String {
        if let failure = error as? WorkspaceOAuth.Failure { return failure.localizedDescription }
        guard let api = error as? APIError else { return error.localizedDescription }
        switch api.code {
        case "mailbox_gmail_oauth_disabled":
            return "This server doesn't offer Google sign-in for single mailboxes. Use an app password, or connect the whole Workspace domain."
        case "google_personal_app_password":
            return "Personal Gmail addresses connect with an app password."
        case "mailbox_provider_not_configured":
            let name = provider?.label ?? "this provider's"
            return "This server has no \(name) sign-in set up. The operator adds it to the server's configuration, or a workspace admin saves the workspace's own app under Mailbox setup > Sign-in apps."
        case "mailbox_oauth_return_origin":
            return "This server can't return the sign-in to the app. Use another option below."
        default:
            return api.errorDescription ?? error.localizedDescription
        }
    }

    /// True when the server refused for a reason the member can't fix by trying again.
    static func isUnavailable(_ error: Error) -> Bool {
        if let failure = error as? WorkspaceOAuth.Failure { return failure == .unsupportedServer }
        let codes: Set<String> = ["mailbox_gmail_oauth_disabled", "mailbox_provider_not_configured", "mailbox_oauth_return_origin"]
        return codes.contains((error as? APIError)?.code ?? "")
    }
}

/// Every way to get one mailbox signing in again; present as a sheet from its detail screen.
struct MailboxReconnectSheet: View {
    let account: EmailAccount
    var onReconnected: (EmailAccount) -> Void = { _ in }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var info: MailboxSigninInfo?
    @State private var infoLoaded = false
    @State private var canReturn: Bool?
    @State private var action = WorkspaceAction()
    @State private var signInIssue: String?

    @State private var appPassword = ""
    @State private var imapHost = ""
    @State private var imapPort = "993"
    @State private var imapUser = ""
    @State private var imapPass = ""
    @State private var smtpHost = ""
    @State private var smtpPort = "587"
    @State private var sameLogin = true
    @State private var smtpUser = ""
    @State private var smtpPass = ""
    @State private var confirmAppPassword = false
    @State private var mover = MailboxGrantMover()
    /// The vendor reconnect the member confirmed; an unchanged retry after an unclear answer reuses its key.
    @State private var vendorIntent: MailboxImportIntent?
    @State private var vendorUnsettled = false

    private var provider: MailboxOAuthProvider? { MailboxOAuthProvider(rawValue: account.provider ?? "") }
    private var delegated: Bool { account.isDelegated || info?.method == "google_grant" }
    private var managed: Bool { info?.managed == true }
    private var cleanedAppPassword: String { appPassword.filter { !$0.isWhitespace } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    WorkspaceRow(account.name?.isEmpty == false ? account.name ?? "" : account.email,
                                 methodSummary, symbol: "envelope", value: account.statusLabel)
                }

                if managed {
                    Section {
                        Text("Warmbly Cloud holds this mailbox's sign-in. Reconnect it on the cloud workspace; this instance picks the new sign-in up from there.")
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                } else if delegated {
                    grantSection
                } else {
                    if let provider { providerSection(provider) }
                    if provider == .gmail, info?.options?.appPassword ?? (info == nil) { appPasswordSection }
                    if (account.provider ?? "") == "smtp_imap" { credentialsSection }
                }

                if !managed, let vendor = info?.options?.vendor { vendorSection(vendor) }
                if !managed, !delegated, let grant = info?.options?.grant { moveToGrantSection(grant) }

                if let last = info?.switch {
                    Section("Last vendor reconnect") {
                        LabeledContent("Status", value: last.status.replacingOccurrences(of: "_", with: " ").capitalized)
                        if let message = last.message, !message.isEmpty { Text(message).foregroundStyle(WTheme.inkSecondary) }
                    }
                }
            }
            .navigationTitle("Reconnect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .workspaceAction(action)
            .task(id: account.id) { await load() }
            .sheet(isPresented: $mover.reviewing) {
                if let plan = mover.plan {
                    MailboxGrantMoveReview(plan: plan) { sendMove(plan) }
                }
            }
            .onDisappear { clearSecrets() }
            // A move or reconnect prepared for one member, workspace or role is never sent for another.
            .onChange(of: env.session.workspaceOwner) { _, _ in
                clearSecrets()
                mover.reset()
                vendorIntent = nil
                vendorUnsettled = false
            }
            .onChange(of: env.session.canAct(.manageEmails)) { _, allowed in
                if !allowed { mover.reset() }
            }
            .confirmationDialog("Switch to an app password?", isPresented: $confirmAppPassword, titleVisibility: .visible) {
                Button("Switch") { switchToAppPassword() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The mailbox stops using Google sign-in and connects to Gmail's IMAP and SMTP with this app password. The password is checked before it's saved.")
            }
        }
    }

    private var methodSummary: String {
        if managed { return "Signed in on Warmbly Cloud" }
        if delegated { return "Connected through an administrator's grant" }
        switch info?.method {
        case "google_signin": return "Signs in with Google"
        case "app_password": return "Signs in with an app password"
        default: break
        }
        switch provider {
        case .gmail: return "Signs in with Google"
        case .outlook: return "Signs in with Microsoft"
        case nil: return "Signs in with SMTP and IMAP logins"
        }
    }

    // MARK: - Sections

    private func providerSection(_ provider: MailboxOAuthProvider) -> some View {
        Section {
            Button {
                signInIssue = nil
                action.run {
                    do {
                        let renewed = try await MailboxSignIn.reconnect(env.api, accountID: account.id)
                        finish(renewed, notice: "\(renewed.email) is signed in again.")
                    } catch {
                        if MailboxSignIn.isUnavailable(error) { canReturn = false }
                        if case WorkspaceOAuth.Failure.cancelled = error { return }
                        if error is WorkspaceOAuth.Failure || MailboxSignIn.isUnavailable(error) {
                            signInIssue = MailboxSignIn.message(error, provider: provider)
                            return
                        }
                        throw WorkspaceIssue(MailboxSignIn.message(error, provider: provider))
                    }
                }
            } label: {
                Label("Sign in with \(provider.label) again", systemImage: "person.badge.key")
            }
            .disabled(canReturn == false)
            if let signInIssue {
                Text(signInIssue).font(.footnote).foregroundStyle(WTheme.negative)
            }
            if canReturn == false {
                OAuthReturnRecheck(canReturn: $canReturn) { signInIssue = nil }
            }
        } header: {
            Text("\(provider.label) sign-in")
        } footer: {
            Text(canReturn == false
                 ? "This server can't return a \(provider.label) sign-in to the app. Use another option on this screen, or check again once the server is updated."
                 : "Sign in as \(account.email). Another account is refused, so nothing gets crossed.")
        }
    }

    private var appPasswordSection: some View {
        Section {
            SecureField("16-letter app password", text: $appPassword)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Use this app password") { confirmAppPassword = true }
                .disabled(cleanedAppPassword.count < 16)
            Link("Create an app password", destination: URL(string: "https://myaccount.google.com/apppasswords")!)
        } header: {
            Text("App password")
        } footer: {
            Text("Works without Google sign-in. Needs 2-Step Verification on the account; a Workspace admin can block app passwords.")
        }
    }

    private var credentialsSection: some View {
        Group {
            Section {
                TextField("imap.example.com", text: $imapHost).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Port", text: $imapPort).keyboardType(.numberPad)
                TextField("Username", text: $imapUser).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $imapPass)
            } header: {
                Text("Incoming mail (IMAP)")
            }
            Section {
                TextField("smtp.example.com", text: $smtpHost).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Port, 465 or 587", text: $smtpPort).keyboardType(.numberPad)
                Toggle("Same login as IMAP", isOn: $sameLogin)
                if !sameLogin {
                    TextField("Username", text: $smtpUser).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Password", text: $smtpPass)
                }
                Button("Check and save") { saveCredentials() }
                    .disabled(!credentialsValid)
            } header: {
                Text("Outgoing mail (SMTP)")
            } footer: {
                Text("Both logins are checked with the server before they replace the old ones. The address and settings stay the same.")
            }
        }
    }

    private var grantSection: some View {
        Section {
            Text("An administrator's grant over the domain connects this mailbox, so it has no sign-in of its own. When the grant stops working, checking it again usually brings every mailbox on it back.")
                .foregroundStyle(WTheme.inkSecondary)
            if let grantID = account.domainGrantID {
                Button("Check the grant") {
                    action.run {
                        let grant: MailboxGrant = try await env.api.post("emails/grants/\(grantID)/check")
                        action.notice = grant.isActive
                            ? "The grant over \(grant.name) works."
                            : (grant.lastError ?? "The grant over \(grant.name) isn't working. An administrator approves it again from Mailbox setup.")
                    }
                }
            }
        } header: {
            Text("Domain grant")
        }
    }

    private func vendorSection(_ vendor: MailboxSigninInfo.Options.Vendor) -> some View {
        Section {
            Button(vendorUnsettled ? "Send the same reconnect again" : "Reconnect through \(vendor.label)") {
                reconnectThroughVendor(vendor)
            }
            .disabled(!env.session.canAct(.manageEmails) || action.busy)
            if vendorUnsettled {
                Text("Warmbly couldn't confirm \(vendor.label) started. Its last reconnect below shows where it stands. Sending again repeats the same request, so it isn't started twice while the server still has the first answer.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
        } header: {
            Text("Inbox vendor")
        } footer: {
            Text("The vendor signs in as the mailbox for you, with nothing to type.")
        }
    }

    private var moveSelection: [MailboxGrantMoveRequest] { [MailboxGrantMoveRequest(accountID: account.id, email: account.email)] }

    private func moveToGrantSection(_ grant: MailboxSigninInfo.Options.Grant) -> some View {
        Section {
            Button("Move onto the \(grant.domain) grant…") {
                Task { await mover.prepare(env.api, session: env.session, grantID: grant.id, mailboxes: moveSelection) }
            }
            .disabled(!env.session.canAct(.manageEmails) || [.checking, .sending, .tracking].contains(mover.phase))
            MailboxGrantMoveStatus(mover: mover) {
                if let plan = mover.plan { sendMove(plan) }
            }
        } header: {
            Text("Domain grant")
        } footer: {
            Text("An administrator already approved Warmbly for \(grant.domain). You review who moves before anything is sent.")
        }
        .task(id: mover.job?.id) {
            guard mover.phase == .tracking else { return }
            await mover.track(env.api, owner: mover.plan?.owner)
            if mover.phase == .finished { await reloadAfterMove() }
        }
    }

    private func sendMove(_ plan: MailboxGrantMovePlan) {
        mover.confirm(plan, api: env.api, session: env.session, action: action, selection: moveSelection) {}
    }

    /// The row only changes once the import reports this mailbox moved.
    private func reloadAfterMove() async {
        guard let job = mover.job, job.count("updated") + job.count("connected") > 0,
              let renewed: EmailAccount = try? await env.api.get("emails/\(account.id)") else { return }
        onReconnected(renewed)
        await load()
    }

    // MARK: - Actions

    private var credentialsValid: Bool {
        let port = Int(smtpPort) ?? 0
        return !imapHost.trimmingCharacters(in: .whitespaces).isEmpty && (Int(imapPort) ?? 0) > 0
            && !imapUser.isEmpty && !imapPass.isEmpty
            && !smtpHost.trimmingCharacters(in: .whitespaces).isEmpty && (port == 465 || port == 587)
            && (sameLogin || (!smtpUser.isEmpty && !smtpPass.isEmpty))
    }

    private func load() async {
        if imapUser.isEmpty { imapUser = account.email }
        async let signin: MailboxSigninInfo? = try? env.api.get("emails/\(account.id)/signin")
        async let returns = WorkspaceOAuth.canReturnToApp()
        let loaded = await (signin, returns)
        info = loaded.0
        canReturn = loaded.1
        infoLoaded = true
    }

    private struct VendorReconnectAnswer: Decodable {
        struct Row: Decodable {
            var emailAccountID: String
            var status: String
            var message: String?
            enum CodingKeys: String, CodingKey {
                case status, message
                case emailAccountID = "email_account_id"
            }
        }
        var data: [Row]
    }

    /// One confirmed reconnect per tap; an unclear answer keeps its key, so trying again can't start a second one.
    private func reconnectThroughVendor(_ vendor: MailboxSigninInfo.Options.Vendor) {
        guard let owner = env.session.workspaceOwner,
              let intent = MailboxImportIntent.confirm("emails/vendors/\(vendor.connectionID)/reconnect",
                                                       ["email_account_ids": [account.id]], owner: owner, pending: vendorIntent) else { return }
        vendorIntent = intent
        let connectionID = vendor.connectionID
        action.run({
            // Also checked when a fresh sign-in reruns it: the same vendor connection, workspace and access as confirmed.
            guard env.session.workspaceOwner == owner, env.session.canAct(.manageEmails),
                  info?.options?.vendor?.connectionID == connectionID else {
                if vendorIntent == intent { vendorIntent = nil }
                vendorUnsettled = false
                throw WorkspaceIssue("This mailbox's vendor connection or your access changed, so nothing was sent. Check its last reconnect below before trying again.")
            }
            do {
                let answer: VendorReconnectAnswer = try await intent.sendDecoding(env.api)
                if vendorIntent == intent { vendorIntent = nil }
                vendorUnsettled = false
                let rows = answer.data.filter { $0.emailAccountID.lowercased() == account.id.lowercased() }
                switch Self.vendorRowStatus(rows) {
                case .failed:
                    action.error = rows.first?.message.flatMap { $0.isEmpty ? nil : $0 } ?? "\(vendor.label) couldn't sign in as \(account.email)."
                case .connected:
                    action.notice = "\(account.email) is connected again through \(vendor.label)."
                case .inProgress:
                    action.notice = "\(vendor.label) is signing in again as \(account.email). It reconnects on its own when it finishes."
                case .missing:
                    action.error = "The server's answer didn't include \(account.email), so Warmbly can't say whether \(vendor.label) started. Check its last reconnect below before trying again."
                case .duplicate:
                    action.error = "The server listed \(account.email) more than once, so where it stands is unclear. Check its last reconnect below before trying again."
                case .unknown:
                    action.error = "The server reported a status Warmbly doesn't recognize for \(account.email). Check its last reconnect below before trying again."
                }
                await load()
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch {
                if MailboxImportIntent.outcomeLost(error) {
                    vendorIntent = nil
                    vendorUnsettled = false
                    await load()
                    throw WorkspaceIssue("The server couldn't say whether \(vendor.label) started. Check its last reconnect before trying again.")
                }
                if MailboxImportIntent.unsettled(error) || error is CancellationError {
                    vendorUnsettled = true
                    await load()
                    return
                }
                if vendorIntent == intent { vendorIntent = nil }
                vendorUnsettled = false
                throw error
            }
        }, in: owner.orgID)
    }

    private enum VendorRowStatus { case missing, duplicate, connected, failed, inProgress, unknown }

    /// What the answer says about this one mailbox, read from `vendorconn`'s reconnect statuses.
    private static func vendorRowStatus(_ rows: [VendorReconnectAnswer.Row]) -> VendorRowStatus {
        guard let row = rows.first else { return .missing }
        guard rows.count == 1 else { return .duplicate }
        switch row.status {
        case "connected": return .connected
        case "failed": return .failed
        case "queued", "trusting", "signing_in": return .inProgress
        default: return .unknown
        }
    }

    /// Typed secrets never outlive the screen or the workspace they were typed for.
    private func clearSecrets() {
        appPassword = ""
        imapPass = ""
        smtpPass = ""
    }

    private func switchToAppPassword() {
        let password = cleanedAppPassword
        action.run {
            let renewed: EmailAccount = try await env.api.post("emails/onboarding/app-password/\(account.id)",
                                                               body: AppPasswordSwitchBody(appPassword: password))
            appPassword = ""
            finish(renewed, notice: "\(renewed.email) now signs in with the app password.")
        }
    }

    private func saveCredentials() {
        let imapPortValue = Int(imapPort) ?? 993
        let smtpPortValue = Int(smtpPort) ?? 587
        let imap = MailboxServerCredentials(username: imapUser.trimmingCharacters(in: .whitespaces), password: imapPass,
                                            host: imapHost.trimmingCharacters(in: .whitespaces), port: imapPortValue,
                                            security: MailboxConnectFlow.security(forPort: imapPortValue))
        let smtp = MailboxServerCredentials(username: sameLogin ? imap.username : smtpUser.trimmingCharacters(in: .whitespaces),
                                            password: sameLogin ? imapPass : smtpPass,
                                            host: smtpHost.trimmingCharacters(in: .whitespaces), port: smtpPortValue,
                                            security: MailboxConnectFlow.security(forPort: smtpPortValue))
        action.run {
            let renewed: EmailAccount = try await env.api.put("emails/onboarding/smtp-imap/\(account.id)",
                                                              body: MailboxCredentialsBody(smtp: smtp, imap: imap))
            imapPass = ""
            smtpPass = ""
            finish(renewed, notice: "\(renewed.email) is connected again.")
        }
    }

    private func finish(_ renewed: EmailAccount, notice: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onReconnected(renewed)
        action.notice = notice
    }
}

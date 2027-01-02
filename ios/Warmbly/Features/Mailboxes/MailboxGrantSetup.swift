import SwiftUI
import UIKit

/// Records an admin grant over a Google Workspace domain (sign-in or DNS proof) or Microsoft 365 org (Global Admin consent, here or by link).
struct MailboxGrantSetupView: View {
    let provider: GrantProvider
    var config: MailboxGrantConfig?
    /// Prefills the Google domain or the Microsoft consent domain.
    var domainHint = ""
    /// Microsoft: an organization already connected here, approved again; no other is accepted.
    var approving: MailboxGrant?
    var onCreated: (MailboxGrant) -> Void = { _ in }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var action = WorkspaceAction()
    @State private var canReturn: Bool?

    // Google
    @State private var domain = ""
    @State private var adminEmail = ""
    @State private var googleStart: GoogleGrantStart?
    /// The return the Google start was made for; its sign-in has to come back the same way.
    @State private var googleReturn: WorkspaceOAuth.Return?

    // Microsoft
    @State private var consentDomain = ""
    @State private var consentLink: MicrosoftConsentLink?

    private var trimmedDomain: String { domain.trimmingCharacters(in: .whitespaces).lowercased() }
    private var trimmedAdmin: String { adminEmail.trimmingCharacters(in: .whitespaces).lowercased() }
    private var googleInputValid: Bool {
        !trimmedDomain.isEmpty && trimmedDomain.contains(".") && trimmedAdmin.hasSuffix("@" + trimmedDomain)
    }

    var body: some View {
        Form {
            if config?.enabled(provider) == false {
                notConfiguredSection
            } else if provider == .google {
                googleSections
            } else {
                microsoftSections
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(approving != nil ? "Approve again" : provider == .google ? "Workspace domain" : "Microsoft 365")
        .navigationBarTitleDisplayMode(.inline)
        .workspaceAction(action)
        .task {
            if domain.isEmpty, consentDomain.isEmpty, !domainHint.isEmpty {
                domain = domainHint
                consentDomain = domainHint
            }
            canReturn = await WorkspaceOAuth.canReturnToApp()
        }
    }

    private var notConfiguredSection: some View {
        Section {
            Text(provider == .google
                 ? "This server can't connect whole Google Workspace domains yet."
                 : "This server can't connect whole Microsoft 365 organizations yet.")
            let missing = config?.missing(provider) ?? []
            if !missing.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("The operator sets these in the server's configuration:")
                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    ForEach(missing, id: \.self) { Text($0).font(.footnote.monospaced()).textSelection(.enabled) }
                }
            }
        } footer: {
            Text("Single mailboxes still connect with their own sign-in, an app password or IMAP and SMTP.")
        }
    }

    // MARK: - Google

    @ViewBuilder private var googleSections: some View {
        Section {
            Text("A super admin opens the Google Admin console, goes to Security > Access and data control > API controls > Manage Domain Wide Delegation, and adds a new client with this ID and these scopes.")
                .font(.subheadline)
                .foregroundStyle(WTheme.inkSecondary)
            if let client = config?.googleClientID, !client.isEmpty {
                copyRow("Client ID", client)
            }
            let scopes = (config?.googleScopes ?? []).joined(separator: ",")
            if !scopes.isEmpty { copyRow("OAuth scopes", scopes) }
        } header: {
            Text("1. Authorize Warmbly")
        } footer: {
            if config?.googleNewGrants == false {
                Text("This server only proves again domains the workspace already has a grant for.")
            }
        }

        Section {
            TextField("company.com", text: $domain)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(googleStart != nil)
            TextField("admin@company.com", text: $adminEmail)
                .keyboardType(.emailAddress)
                .textContentType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(googleStart != nil)
            if googleStart == nil {
                Button("Continue") { startGoogle() }
                    .disabled(!googleInputValid)
            } else {
                Button("Change the domain", role: .destructive) { googleStart = nil }
            }
        } header: {
            Text("2. The domain and its administrator")
        } footer: {
            Text("The administrator's address must be on the domain.")
        }

        if let start = googleStart {
            if start.method == "signin", let raw = start.url, let url = URL(string: raw), let state = start.state {
                Section {
                    Button {
                        signInGoogle(url: url, state: state)
                    } label: {
                        Label("Sign in as \(trimmedAdmin)", systemImage: "person.badge.key")
                    }
                    .disabled(canReturn == false || googleReturn == nil)
                    if canReturn == false {
                        OAuthReturnRecheck(canReturn: $canReturn) { action.error = nil }
                    }
                } header: {
                    Text("3. Prove the domain")
                } footer: {
                    if canReturn == false {
                        Text("This server can't return this sign-in to the app. Prove the domain with the DNS record below, or check again once the server is updated.")
                    } else if googleReturn == nil {
                        // The start was made without an app return, so its sign-in would end on the dashboard.
                        Text("This proof started before the server could return a sign-in to the app. Choose Change the domain, then Continue, to sign in here, or use the DNS record below.")
                    } else {
                        Text("Google confirms the address is an administrator of \(trimmedDomain).")
                    }
                }
            }
            Section {
                copyRow("Host", start.txtName)
                copyRow("TXT value", start.txtValue)
                Button("Check the DNS record") { finishGoogleDNS() }
            } header: {
                Text(start.method == "signin" ? "Or prove it with DNS" : "3. Prove the domain with DNS")
            } footer: {
                Text("Add this TXT record at the domain's DNS host. A new record can take a few minutes to be visible.")
            }
        }
    }

    private func startGoogle() {
        let domain = trimmedDomain, admin = trimmedAdmin
        action.run {
            // Without an app return the DNS proof still works, so the start goes ahead either way.
            let via = try? await WorkspaceOAuth.prepareReturn()
            googleStart = try await env.api.post("emails/grants/google/start",
                                                 body: ["domain": domain, "admin_email": admin], query: via?.query ?? [:], idempotent: true)
            googleReturn = via
        }
    }

    private func signInGoogle(url: URL, state: String) {
        Task {
            do {
                guard let via = googleReturn else { throw WorkspaceOAuth.Failure.unsupportedServer }
                let code = try await WorkspaceOAuth.authorize(url: url, state: state, source: "mailbox", via: via)
                // The finish wants a recent sign-in; a retry after one reuses this code.
                action.run {
                    let grant: MailboxGrant = try await env.api.post("emails/grants/google/finish",
                                                                     body: GrantCodeBody(state: state, code: code))
                    created(grant)
                }
            } catch WorkspaceOAuth.Failure.cancelled {
                return
            } catch {
                if case WorkspaceOAuth.Failure.unsupportedServer = error { canReturn = false }
                action.error = MailboxSignIn.message(error)
            }
        }
    }

    private func finishGoogleDNS() {
        let body = GoogleGrantFinishBody(domain: trimmedDomain, adminEmail: trimmedAdmin)
        action.run {
            let grant: MailboxGrant = try await env.api.post("emails/grants/google/finish", body: body)
            created(grant)
        }
    }

    // MARK: - Microsoft

    @ViewBuilder private var microsoftSections: some View {
        Section {
            Button {
                signInMicrosoft()
            } label: {
                Label("Approve as a Global Administrator", systemImage: "person.badge.key")
            }
            .disabled(canReturn == false)
            if canReturn == false {
                OAuthReturnRecheck(canReturn: $canReturn) { action.error = nil }
            }
        } header: {
            Text(approving.map { "Approve \($0.name) again" } ?? "You're the administrator")
        } footer: {
            Text(approveFooter)
        }

        // A consent link can't be held to one organization, so approving again is done here.
        if approving == nil { consentLinkSection }
    }

    private var approveFooter: String {
        if canReturn == false {
            return approving == nil
                ? "This server can't return this sign-in to the app. Send a consent link instead, or check again once the server is updated."
                : "This server can't return this sign-in to the app. Check again once the server is updated."
        }
        return approving == nil
            ? "Microsoft asks you to approve Warmbly for the whole organization, then every mailbox in it can connect."
            : "A Global Administrator of this organization approves Warmbly once more. It then covers every domain in the organization, and its mailboxes keep running."
    }

    private var consentLinkSection: some View {
        Section {
            TextField("company.com", text: $consentDomain)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Create a consent link") { createConsentLink() }
                .disabled(!consentDomain.contains("."))
            if let link = consentLink {
                if link.consented == true {
                    Label("This organization already approved Warmbly.", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(WTheme.positive)
                } else if let raw = link.url, let url = URL(string: raw) {
                    ShareLink(item: url) { Label("Send the link", systemImage: "square.and.arrow.up") }
                    Button {
                        DevClipboard.copy(raw, secret: true)
                        action.notice = "Copied."
                    } label: { Label("Copy the link", systemImage: "doc.on.doc") }
                    if let expires = link.expiresAt {
                        Text("Works once, until \(expires.formatted(date: .omitted, time: .shortened)).")
                            .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
        } header: {
            Text("Someone else is the administrator")
        } footer: {
            Text("They open the link and approve; no Warmbly account needed. The organization appears here once they have.")
        }
    }

    private func signInMicrosoft() {
        Task {
            do {
                let via = try await WorkspaceOAuth.prepareReturn()
                let start: MicrosoftGrantStart = try await env.api.post(
                    "emails/grants/microsoft/start", body: approving.map { ["grant_id": $0.id] } ?? [:], query: via.query)
                guard let url = URL(string: start.url) else { throw WorkspaceOAuth.Failure.unavailable }
                let code = try await WorkspaceOAuth.authorize(url: url, state: start.state, source: "mailbox", via: via)
                action.run {
                    let grant: MailboxGrant = try await env.api.post("emails/grants/microsoft/finish",
                                                                     body: GrantCodeBody(state: start.state, code: code))
                    // A server from before Approve again accepts any organization's administrator.
                    if let approving, grant.id != approving.id {
                        throw WorkspaceIssue("\(grant.name) was approved instead. Sign in as an administrator of \(approving.name).")
                    }
                    created(grant)
                }
            } catch WorkspaceOAuth.Failure.cancelled {
                return
            } catch {
                if case WorkspaceOAuth.Failure.unsupportedServer = error { canReturn = false }
                action.error = MailboxSignIn.message(error)
            }
        }
    }

    private func createConsentLink() {
        let domain = consentDomain.trimmingCharacters(in: .whitespaces).lowercased()
        action.run {
            consentLink = try await env.api.post("emails/grants/microsoft/consent-links", body: ["domain": domain], idempotent: true)
        }
    }

    // MARK: - Shared

    private func created(_ grant: MailboxGrant) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onCreated(grant)
        dismiss()
    }

    private func copyRow(_ label: String, _ value: String) -> some View {
        Button {
            UIPasteboard.general.string = value
            action.notice = "\(label) copied."
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label).font(.footnote.weight(.semibold)).foregroundStyle(WTheme.inkSecondary)
                    Spacer()
                    Image(systemName: "doc.on.doc").font(.footnote).foregroundStyle(WTheme.accent)
                }
                Text(value).font(.footnote.monospaced()).foregroundStyle(WTheme.ink).lineLimit(4)
            }
        }
        .accessibilityHint("Copies the value")
    }
}

/// One grant: state, recheck, directory and removal; connecting and removing need a recent sign-in.
struct MailboxGrantDetailView: View {
    @State var grant: MailboxGrant
    var onChange: () -> Void = {}

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var action = WorkspaceAction()
    @State private var users: [GrantDirectoryUser]?
    @State private var usersIssue: String?
    @State private var picked: Set<String> = []
    @State private var query = ""
    /// The member's remembered import warmup, the same choices a file or vendor import offers.
    @State private var defaults = MailboxImportDefaults()
    @State private var job: MailboxImportJob?
    @State private var confirmRemove = false
    @State private var approvingAgain = false
    @State private var confirmConnect = false
    /// The connect the member confirmed; an unchanged retry after an unsettled answer sends exactly this.
    @State private var pendingConnect: MailboxImportIntent?
    /// Tracking and redirect choices for the picked accounts' domains.
    @State private var domains = ImportDomainChoiceModel()
    /// Domain choices the last accepted connect carried, for what is left to do.
    @State private var sentDomains: (choices: MailboxImportDomainChoices, dnsLeft: Int)?
    /// What the open confirmation shows; only this is ever sent from it.
    @State private var review: ConnectReview?

    /// A connect as the screen would send it now: exact bytes and what they cover.
    private struct ConnectRequest: Equatable {
        var path: String
        var body: Data
        var ids: [String]
        var settings: MailboxImportWarmup
        var chosen: MailboxImportDomainChoices
        var dnsLeft: Int
    }

    /// A shown confirmation, and who, where and under which sign-in it was shown.
    private struct ConnectReview: Equatable {
        var request: ConnectRequest
        var owner: WorkspaceOwner
        var origin: String
        var identity: Int
        var summary: String
    }

    private var canConnect: Bool { env.session.canAct(.manageEmails) }

    /// Picked accounts this directory still offers, so a row that left or changed is never sent.
    private var confirmedIDs: [String] {
        let choosable = Set((users ?? []).filter(Self.choosable).map(\.id))
        return picked.filter(choosable.contains).sorted()
    }

    /// The domains of the picked accounts the directory still offers.
    private var pickedDomains: [String] {
        let ids = Set(confirmedIDs)
        return Set((users ?? []).filter { ids.contains($0.id) }.compactMap { $0.email.split(separator: "@").last.map { String($0).lowercased() } }).sorted()
    }

    private var domainKey: String { grant.id + "|" + (env.session.currentOrgID ?? "") + "|" + pickedDomains.joined(separator: ",") }

    /// Why the connect can't be confirmed yet, or nil.
    private var connectIssue: String? {
        if confirmedIDs.isEmpty { return "Pick at least one account." }
        if let limit = MailboxImportLimits.selectionIssue(confirmedIDs.count) { return limit }
        if !defaults.loaded { return "Loading your import choices." }
        if let issue = defaults.settings.issue { return issue }
        return domains.issue
    }

    private static func choosable(_ user: GrantDirectoryUser) -> Bool {
        user.enabled && (!user.connected || user.upgrade == true)
    }

    private var filtered: [GrantDirectoryUser] {
        let all = users ?? []
        guard !query.isEmpty else { return all }
        return all.filter { ($0.email + " " + $0.name).localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Provider", value: grant.provider.label)
                LabeledContent(grant.provider == .google ? "Domain" : "Domains", value: grant.name)
                if let admin = grant.adminEmail, !admin.isEmpty { LabeledContent("Administrator", value: admin) }
                LabeledContent("Mailboxes", value: "\(grant.mailboxes ?? 0)")
                HStack {
                    Text("Status")
                    Spacer()
                    StatusPill(text: grant.isActive ? "active" : grant.status, tone: grant.isActive ? .emerald : .rose)
                }
                if let error = grant.lastError, !error.isEmpty {
                    Text(error).font(.footnote).foregroundStyle(WTheme.negative)
                }
                Button("Check again") { check() }
                if grant.provider == .microsoft, canConnect {
                    Button("Approve again") { approvingAgain = true }
                }
            } footer: {
                if grant.provider == .microsoft, grant.coversTenant == false {
                    Text("Mailboxes on another domain of this organization show up once a Global Administrator chooses Approve again.")
                }
            }

            if let job { jobSection(job) }

            if grant.isActive, canConnect, !domains.usable.isEmpty {
                Section {
                    ImportDomainChoicesCard(model: domains) { Task { await domains.retry(pickedDomains, api: env.api) } }
                        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                } header: {
                    Text("Domains")
                } footer: {
                    Text("Applied to each picked account's domain as it connects. Nothing changes on a domain you leave out.")
                }
            }

            if grant.isActive {
                Section {
                    MailboxImportWarmupCard(defaults: defaults)
                        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                    if let usersIssue {
                        Label(usersIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                        Button("Try again") { Task { await loadUsers() } }
                    } else if users == nil {
                        HStack { ProgressView(); Text("Reading the directory…").foregroundStyle(WTheme.inkSecondary) }
                    } else if filtered.isEmpty {
                        Text(query.isEmpty ? "No accounts in the directory." : "No account matches.").foregroundStyle(WTheme.inkSecondary)
                    } else {
                        ForEach(filtered) { user in userRow(user) }
                    }
                } header: {
                    Text("Directory")
                } footer: {
                    if let limit = MailboxImportLimits.selectionIssue(confirmedIDs.count) {
                        Text(limit).foregroundStyle(WTheme.negative)
                    } else {
                        Text("Pick accounts to connect, including ones added since you connected it. Nobody has to sign in again. An account that already signs in on its own moves onto the grant and keeps its history.")
                    }
                }
            }

            Section {
                Button("Remove grant", role: .destructive) { confirmRemove = true }
            } footer: {
                Text("Mailboxes connected through it stop sending and syncing until they connect another way.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(grant.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Find an account")
        .toolbar {
            if grant.isActive, canConnect {
                ToolbarItem(placement: .confirmationAction) {
                    let count = confirmedIDs.count
                    Button(count == 0 ? "Connect" : "Connect \(count)") { Task { await openReview() } }
                        .disabled(connectIssue != nil || action.busy)
                }
            }
        }
        .confirmationDialog("Connect \(MailboxSourceText.mailboxes(review?.request.ids.count ?? 0))?", isPresented: $confirmConnect,
                            titleVisibility: .visible, presenting: review) { shown in
            Button("Connect") { Task { await connect(shown) } }
            Button("Cancel", role: .cancel) {}
        } message: { shown in
            Text(shown.summary)
        }
        // A confirmation shown for one member or workspace never sends for another.
        .onChange(of: env.session.workspaceOwner) { _, _ in
            confirmConnect = false
            review = nil
        }
        .confirmationDialog("Remove the grant over \(grant.name)?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove grant", role: .destructive) { remove() }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $approvingAgain) {
            NavigationStack {
                MailboxGrantSetupView(provider: .microsoft, approving: grant) { approved in
                    grant = approved
                    // Starts the mailboxes that stopped while the permission was gone, then reads the directory.
                    check()
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { approvingAgain = false } }
                }
            }
        }
        .boundToWorkspace()
        .workspaceAction(action)
        .task(id: grant.id) { if grant.isActive, users == nil { await loadUsers() } }
        .task(id: env.session.currentOrgID) { await loadDefaults() }
        .task(id: job?.id) { await pollJob() }
        .task(id: domainKey) {
            // Waits for the picks to settle, then reads only domains not read yet.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await domains.load(pickedDomains, owner: env.session.workspaceOwner, source: "grant:" + grant.id, api: env.api)
        }
        .refreshable { await loadUsers() }
    }

    private var connectSummary: String {
        let warmup: String
        switch defaults.settings.sendable.warmup {
        case .some(true): warmup = "Warmup starts on each."
        case .some(false): warmup = "Warmup is turned off on each."
        case .none: warmup = "Warmup stays as each mailbox has it."
        }
        return (["\(warmup) Accounts already connected with their own sign-in move onto the grant. New mailboxes count toward the workspace's mailbox allowance and connect in the background."]
            + domains.summary).joined(separator: " ")
    }

    private func userRow(_ user: GrantDirectoryUser) -> some View {
        let choosable = Self.choosable(user)
        return Button {
            guard choosable else { return }
            if picked.contains(user.id) { picked.remove(user.id) } else { picked.insert(user.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: picked.contains(user.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(picked.contains(user.id) ? WTheme.accent : WTheme.inkTertiary)
                    .opacity(choosable ? 1 : 0.3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(user.email).foregroundStyle(WTheme.ink).lineLimit(1).truncationMode(.middle)
                    let note = !user.enabled ? "Suspended in the directory"
                        : user.upgrade == true ? "Connected with its own sign-in; moves onto the grant"
                        : user.connected ? "Connected" : user.name
                    if !note.isEmpty { Text(note).font(.footnote).foregroundStyle(WTheme.inkSecondary) }
                }
            }
        }
        .disabled(!choosable)
        .accessibilityAddTraits(picked.contains(user.id) ? .isSelected : [])
    }

    private func jobSection(_ job: MailboxImportJob) -> some View {
        Section("Connecting") {
            ProgressView(value: Double(job.finished), total: Double(max(job.total, 1)))
            LabeledContent("Connected", value: "\(job.count("connected") + job.count("updated"))")
            if job.count("failed") > 0 { LabeledContent("Failed", value: "\(job.count("failed"))") }
            ForEach(job.causes ?? [], id: \.self) { cause in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(cause.title) (\(cause.count))").font(.subheadline.weight(.medium))
                    Text(cause.fix).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            }
            if let sentDomains, let next = MailboxImportFollowUp.text(sentDomains.choices, dnsLeft: sentDomains.dnsLeft) {
                Text(next).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                NavigationLink { SendingDomainsView() } label: { Label("Open Sending domains", systemImage: "globe") }
            }
        }
    }

    private func check() {
        let before = Set(grant.domains ?? [])
        action.run {
            do {
                grant = try await env.api.post("emails/grants/\(grant.id)/check")
            } catch {
                // A refused check leaves the grant invalid and its mailboxes stopped.
                if let fresh: MailboxGrant = try? await env.api.get("emails/grants/\(grant.id)") { grant = fresh }
                onChange()
                throw error
            }
            onChange()
            guard grant.isActive else { return }
            let added = (grant.domains ?? []).filter { !before.contains($0) }
            action.notice = added.isEmpty ? "\(grant.name) is working."
                : "Working. Found \(added.count) new \(added.count == 1 ? "domain" : "domains")" + (added.count <= 3 ? ": " + added.joined(separator: ", ") : "") + "."
            await loadUsers()
        }
    }

    private func loadUsers() async {
        let grantID = grant.id, owner = env.session.workspaceOwner
        usersIssue = nil
        do {
            struct Page: Decodable { var data: [GrantDirectoryUser] }
            let page: Page = try await env.api.get("emails/grants/\(grantID)/users")
            // Another member or workspace owns the screen now.
            guard env.session.workspaceOwner == owner, grant.id == grantID else { return }
            users = page.data
            picked.formIntersection(Set(page.data.filter(Self.choosable).map(\.id)))
            // The read can add the tenant's new domains to the grant.
            let known = Set((grant.domains ?? []).map { $0.lowercased() })
            let seen = Set(page.data.compactMap { $0.email.split(separator: "@").last.map { String($0).lowercased() } })
            if grant.provider == .microsoft, !seen.isSubset(of: known) {
                if let fresh: MailboxGrant = try? await env.api.get("emails/grants/\(grantID)"),
                   env.session.workspaceOwner == owner, grant.id == grantID { grant = fresh }
                onChange()
            }
        } catch is CancellationError {
            return
        } catch {
            guard env.session.workspaceOwner == owner, grant.id == grantID else { return }
            usersIssue = error.localizedDescription
        }
    }

    /// Remembered choices, or warmup on for new mailboxes as before when nothing is remembered.
    private func loadDefaults() async {
        await defaults.load(env)
        guard defaults.canWarmup, defaults.loaded, !defaults.hasSaved, defaults.draft == nil else { return }
        let s = MailboxImportWarmup.suggested
        defaults.edit { $0 = MailboxImportWarmup(warmup: true, start: s.start, max: s.max, increase: s.increase, replyRate: s.replyRate) }
        defaults.rememberNext = false
    }

    /// The connect the screen would send now; throws why not. Picks the directory no longer offers are cleared and refused, never dropped silently.
    private func connectRequest(_ owner: WorkspaceOwner) throws -> ConnectRequest {
        guard let users else { throw WorkspaceIssue("The directory isn't loaded. Nothing was sent.") }
        let offered = Set(users.filter(Self.choosable).map(\.id))
        let gone = picked.subtracting(offered)
        if !gone.isEmpty {
            picked.formIntersection(offered)
            throw WorkspaceIssue("\(MailboxSourceText.mailboxes(gone.count)) you picked \(gone.count == 1 ? "isn't" : "aren't") available to connect any more, so \(gone.count == 1 ? "it was" : "they were") cleared. Review the picks; nothing was sent.")
        }
        if let issue = connectIssue { throw WorkspaceIssue(issue) }
        guard domains.covers(pickedDomains, owner: owner, source: "grant:" + grant.id) else {
            throw WorkspaceIssue("Still reading the picked accounts' domains. Try again in a moment; nothing was sent.")
        }
        let ids = confirmedIDs
        let settings = defaults.settings.sendable
        // Only reviewed domains of accounts still picked, for this member and workspace.
        let reviewed = domains.owner == owner ? domains.infos.filter { pickedDomains.contains($0.domain) } : []
        let chosen = domains.picks.options(reviewed)
        var options = MailboxFileImportOptions(onExisting: "update", settings: settings)
        options.apply(chosen)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(GrantImportBody(userIDs: ids, options: options)) else { throw WorkspaceIssue("Nothing was sent.") }
        return ConnectRequest(path: "emails/grants/\(grant.id)/connect", body: data, ids: ids, settings: settings,
                              chosen: chosen, dnsLeft: domains.picks.dnsFollowUps(reviewed))
    }

    /// Freezes what the confirmation shows, for this member, workspace, server and sign-in.
    private func openReview() async {
        guard canConnect, !action.busy, let owner = env.session.workspaceOwner else { return }
        let identity = await env.api.identity
        guard env.session.workspaceOwner == owner else { return }
        do {
            let request = try connectRequest(owner)
            review = ConnectReview(request: request, owner: owner, origin: APIClient.originKey(), identity: identity, summary: connectSummary)
            confirmConnect = true
        } catch {
            action.error = error.localizedDescription
        }
    }

    /// Sends the reviewed connect only while the screen, member, workspace, server, sign-in and role still make exactly it.
    private func connect(_ shown: ConnectReview) async {
        review = nil
        guard !action.busy else { return }
        let identity = await env.api.identity
        guard canConnect, env.session.workspaceOwner == shown.owner, APIClient.originKey() == shown.origin, identity == shown.identity else {
            action.error = "Your sign-in, server, workspace or role changed since you reviewed this, so nothing was sent. Review it again here."
            return
        }
        do {
            guard try connectRequest(shown.owner) == shown.request else {
                action.error = "The picks, their domain choices or the import settings changed since you reviewed them, so nothing was sent. Review and confirm again."
                return
            }
        } catch {
            action.error = error.localizedDescription
            return
        }
        let request = shown.request
        let owner = shown.owner
        let ids = request.ids
        let settings = request.settings
        let chosen = request.chosen
        let dnsLeft = request.dnsLeft
        // An unchanged retry of an unsettled connect keeps its key, so the server answers with the first one.
        let intent: MailboxImportIntent
        if let pending = pendingConnect, pending.path == request.path, pending.owner == owner, pending.body == request.body {
            intent = pending
        } else {
            intent = MailboxImportIntent(path: request.path, owner: owner, body: request.body, key: UUID().uuidString)
        }
        pendingConnect = intent
        action.run({
            // Checked again before every send, including the one after a fresh sign-in.
            let current = await env.api.identity
            guard canConnect, env.session.workspaceOwner == owner, APIClient.originKey() == shown.origin, current == shown.identity else {
                throw WorkspaceIssue("Your sign-in, server, workspace or role changed, so nothing was sent. Review it again here.")
            }
            let started: MailboxImportJob
            do {
                started = try await intent.send(env.api)
            } catch let error as APIError where error.code == "reauth_required" {
                // Refused before it ran; the sign-in's retry sends these same bytes under this key.
                throw error
            } catch is CancellationError {
                // It may have gone out; the intent stays so an unchanged retry settles it.
                throw CancellationError()
            } catch {
                if MailboxImportIntent.outcomeLost(error) {
                    if pendingConnect == intent { pendingConnect = nil }
                    throw MailboxImportIntent.Lost()
                }
                if MailboxImportIntent.unsettled(error) { throw MailboxImportIntent.Unsettled() }
                if pendingConnect == intent { pendingConnect = nil }
                throw error
            }
            if pendingConnect == intent { pendingConnect = nil }
            picked.subtract(ids)
            sentDomains = (chosen, dnsLeft)
            job = started
            onChange()
            if let note = await defaults.remember(env, sent: settings) { action.notice = note }
        }, in: owner.orgID)
    }

    private func pollJob() async {
        guard var current = job, current.isRunning else { return }
        while current.isRunning, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard let fresh: MailboxImportJob = try? await env.api.get("emails/imports/\(current.id)") else { continue }
            current = fresh
            job = fresh
        }
        onChange()
        await loadUsers()
    }

    private func remove() {
        action.run {
            let _: WorkspaceValue = try await env.api.delete("emails/grants/\(grant.id)")
            onChange()
            dismiss()
        }
    }
}

/// `POST /emails/grants/:id/connect` with the full import settings the server accepts.
private struct GrantImportBody: Encodable {
    var userIDs: [String]
    var options: MailboxFileImportOptions

    enum CodingKeys: String, CodingKey {
        case userIDs = "user_ids"
        case options
    }
}

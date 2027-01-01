import SwiftUI

// MARK: - List

/// Mailboxes bought in the store. Cancelling and resuming change what is billed, so they are not offered here.
struct StoreMailboxesView: View {
    let photos: Bool

    var body: some View {
        WorkspaceScreen("Mailboxes", WorkspaceQuery("store/mailboxes", query: ["limit": "100"])) { page, _ in
            let attention = page.rows.filter { $0.text("action_required") == "microsoft_consent" || $0.text("status") == "failed" }
            if !attention.isEmpty {
                Section {
                    StoreNotice(text: "\(StoreText.plural(attention.count, "mailbox needs", "mailboxes need")) attention.",
                                symbol: "exclamationmark.circle", color: WTheme.warning)
                }
            }
            Section {
                WorkspaceRows(page.rows, empty: "No mailboxes bought yet.") { mailbox in
                    NavigationLink {
                        StoreMailboxDetailView(mailbox: mailbox, photos: photos)
                    } label: {
                        StoreMailboxRow(mailbox: mailbox)
                    }
                }
            } footer: {
                Text("Cancelling, resuming and renewals are read only in the app.")
            }
        }
        .storeWorkspaceBound()
    }
}

private struct StoreMailboxRow: View {
    let mailbox: WorkspaceDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(mailbox.text("email")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(1)
                Spacer()
                StoreBadge(StoreMailboxDetailView.state(mailbox), color: StoreMailboxDetailView.stateTone(mailbox))
            }
            Text(summary).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var summary: String {
        let name = [mailbox.text("first_name"), mailbox.text("last_name")].filter { !$0.isEmpty }.joined(separator: " ")
        var parts = [StoreText.provider(mailbox.text("provider"))]
        if !name.isEmpty { parts.insert(name, at: 0) }
        if mailbox.flag("is_admin") { parts.append("Admin") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Detail

struct StoreMailboxDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var mailbox: WorkspaceDocument
    let photos: Bool
    @State private var renaming = false
    @State private var secret: StoreSignInSecret?
    @State private var consent: StoreConsentLink?
    @State private var consentDone = false
    @State private var choosingPhoto = false
    /// What a read of this exact mailbox showed after the approval; nil until one ran.
    @State private var consentCheck: ConsentCheck?
    @State private var checkRun = 0
    /// The member, workspace, server and access the approval was started under; a read runs only under the same.
    @State private var consentKey: String?
    /// Bumped by every local save, so a slower read never overwrites a newer name or photo.
    @State private var localRevision = 0

    private enum ConsentCheck: Equatable {
        case checking, cleared, waiting, unknown(String), gone, inaccessible
    }

    init(mailbox: WorkspaceDocument, photos: Bool) {
        _mailbox = State(initialValue: mailbox)
        self.photos = photos
    }

    private var id: String { mailbox.recordID }

    var body: some View {
        let access = StoreAccess(env.session)
        List {
            Section {
                LabeledContent("Address") { Text(mailbox.text("email")).textSelection(.enabled) }
                LabeledContent("State") { StoreBadge(Self.state(mailbox), color: Self.stateTone(mailbox)) }
                LabeledContent("Provider", value: StoreText.provider(mailbox.text("provider")))
                if mailbox.flag("is_admin") {
                    LabeledContent("Role", value: "Domain administrator")
                }
                if mailbox.flag("paused") {
                    StoreNotice(text: "Sending and warmup are paused until the workspace has a plan.", symbol: "pause.circle", color: WTheme.warning)
                }
                if mailbox.text("failure_reason") == "domain_in_use" {
                    StoreNotice(text: "Google refused the domain because it already has a Google Workspace subscription elsewhere.",
                                symbol: "exclamationmark.triangle", color: WTheme.negative)
                }
                if !mailbox.text("email_account_id").isEmpty, env.session.can(.viewCampaigns) {
                    NavigationLink {
                        ConnectedMailboxDestination(id: mailbox.text("email_account_id"))
                    } label: {
                        Label("Open the connected mailbox", systemImage: "envelope")
                    }
                }
            }

            Section {
                LabeledContent("Sender name", value: senderName.isEmpty ? "Not set" : senderName)
                if access.manage {
                    Button("Change sender name", systemImage: "pencil") { renaming = true }
                        .frame(minHeight: 44)
                }
                if photos {
                    LabeledContent("Profile photo", value: StoreMailboxPhotoSheet.stateLabel(mailbox.text("photo")))
                    if access.manage, MailboxPhotoRun.photoable.contains(mailbox.text("status")) {
                        Button(mailbox.text("photo", "none") == "none" ? "Add a photo" : "Change photo", systemImage: "camera") {
                            choosingPhoto = true
                        }
                        .frame(minHeight: 44)
                    }
                }
            } header: {
                Text("How it appears")
            } footer: {
                if photos { Text("The photo is set at \(StoreText.provider(mailbox.text("provider"))) and can take a while to show.") }
            }

            if access.manage, waitsForAdmin || consentCheck != nil {
                Section {
                    if let consentCheck { consentStatus(consentCheck) }
                    if waitsForAdmin {
                        StoreNotice(text: Self.consentReason(mailbox.text("action_reason")), symbol: "person.badge.shield.checkmark", color: WTheme.warning)
                    }
                    if !waitsForAdmin || consentCheck == .checking {
                        EmptyView()
                    } else if consentDone {
                        StoreNotice(text: "Microsoft 365 already approved Warmbly. The mailbox connects on its own.", symbol: "checkmark.seal", color: WTheme.positive)
                    } else {
                        WorkspaceButton("Microsoft 365 approval", symbol: "checkmark.shield") {
                            // A link started for one member, workspace, role or mailbox never opens after a change.
                            let asked = StoreFlowScope.key(env.session), shown = id
                            let address = mailbox.text("email")
                            let link = try await StoreConsentLink.start(env.api, domainID: mailbox.text("domain_id"),
                                                                        domain: StoreConsentLink.domain(of: address), address: address)
                            guard !asked.isEmpty, StoreFlowScope.key(env.session) == asked, id == shown else { throw StoreFlowScope.changed }
                            consentKey = asked
                            if let link { consent = link } else { consentDone = true; refreshAfterConsent() }
                        }
                    }
                    if consentCheck != nil, consentCheck != .checking {
                        Button("Check again", systemImage: "arrow.clockwise") { refreshAfterConsent() }
                            .frame(minHeight: 44)
                    }
                } header: {
                    Text(waitsForAdmin ? "Waiting on an administrator" : "Microsoft 365 approval")
                }
            }

            if access.manage {
                Section {
                    WorkspaceButton(mailbox.flag("is_admin") ? "Show the admin sign-in" : "Show the sign-in", symbol: "key",
                                    confirmation: mailbox.flag("is_admin")
                                        ? "The admin sign-in opens the whole \(StoreText.provider(mailbox.text("provider"))) organization for this domain. Show it once on this device?"
                                        : "Show this mailbox's password once on this device?") {
                        let value = try await env.api.change(.post, "store/mailboxes/\(id)/sign-in")
                        secret = StoreSignInSecret(document: value.record, mailboxID: id, admin: mailbox.flag("is_admin"),
                                                   provider: StoreText.provider(mailbox.text("provider")))
                    }
                } header: {
                    Text("Sign in")
                } footer: {
                    Text("Warmbly doesn't keep a copy on this device. To keep one, save the sign-in file to a place you pick in Files; that file, and anything you copy, is plain text you keep private. It may ask you to confirm it's you first.")
                }
            }

            Section {
                if mailbox.int("monthly_micros") > 0 {
                    LabeledContent("Next renewal", value: StoreText.money(mailbox.int("monthly_micros")) + " a month")
                }
                if mailbox.int("after_first_year_monthly_micros") > 0 {
                    LabeledContent("After the first year", value: StoreText.money(mailbox.int("after_first_year_monthly_micros")) + " a month")
                }
                if !mailbox.text("paid_through").isEmpty { LabeledContent("Paid through", value: StoreText.day(mailbox.text("paid_through"))) }
                if !mailbox.text("cancels_at").isEmpty { LabeledContent("Ends", value: StoreText.day(mailbox.text("cancels_at"))) }
                if !mailbox.text("cancelled_at").isEmpty { LabeledContent("Switched off", value: StoreText.day(mailbox.text("cancelled_at"))) }
                if !mailbox.text("created_at").isEmpty { LabeledContent("Bought", value: StoreText.day(mailbox.text("created_at"))) }
            } header: {
                Text("Billing")
            } footer: {
                Text("Read only in the app.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(mailbox.text("email"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $choosingPhoto) {
            StoreMailboxPhotoSheet(mailbox: mailbox) { mailbox = $0; localRevision += 1 }
        }
        .sheet(isPresented: $renaming) {
            NavigationStack {
                StoreMailboxRenameView(mailbox: mailbox) { mailbox = $0; localRevision += 1 }
            }
        }
        .sheet(item: $secret) { secret in
            NavigationStack { StoreSignInSheet(secret: secret) }
        }
        .sheet(item: $consent, onDismiss: refreshAfterConsent) { link in
            NavigationStack { StoreConsentSheet(link: link) }
        }
        // Another member, workspace, server or role: an earlier read never lands here.
        .onChange(of: StoreFlowScope.key(env.session)) {
            checkRun += 1
            consentCheck = nil
        }
        .storeWorkspaceBound()
    }

    private var waitsForAdmin: Bool { mailbox.text("action_required") == "microsoft_consent" }

    @ViewBuilder private func consentStatus(_ check: ConsentCheck) -> some View {
        switch check {
        case .checking:
            HStack { Text("Checking this mailbox"); Spacer(); ProgressView() }
                .foregroundStyle(WTheme.inkSecondary)
                .accessibilityElement(children: .combine)
        case .cleared:
            StoreNotice(text: "Read just now: this mailbox no longer waits for the administrator. It shows as \(Self.state(mailbox)) and connects on its own.",
                        symbol: "checkmark.seal", color: WTheme.positive)
        case .waiting:
            StoreNotice(text: "Read just now: this mailbox still waits for the administrator's approval. Connecting can take a few minutes after they approve.",
                        symbol: "hourglass", color: WTheme.warning)
        case let .unknown(reason):
            StoreNotice(text: "\(reason) The state shown is from before the approval.", symbol: "questionmark.circle", color: WTheme.inkSecondary)
        case .gone:
            StoreNotice(text: "This mailbox isn't in the workspace's list any more, so its state can't be shown.", symbol: "tray", color: WTheme.warning)
        case .inaccessible:
            StoreNotice(text: "Your access or workspace changed, so this mailbox wasn't checked.", symbol: "lock", color: WTheme.negative)
        }
    }

    /// Reads this exact mailbox again with a GET; the approval itself is never started again to learn its status.
    private func refreshAfterConsent() {
        checkRun += 1
        let mine = checkRun, shown = id, domainID = mailbox.text("domain_id"), address = mailbox.text("email").lowercased()
        let revision = localRevision, asked = consentKey
        guard let asked, !asked.isEmpty, StoreFlowScope.key(env.session) == asked else {
            consentCheck = .inaccessible
            return
        }
        consentCheck = .checking
        Task {
            guard let scope = await StoreFlowScope.current(env), StoreFlowScope.key(env.session) == asked else {
                if mine == checkRun { consentCheck = .inaccessible }
                return
            }
            let result: ConsentCheck
            var current: WorkspaceDocument?
            do {
                let read = try await scope.run { try await WorkspaceQuery("store/mailboxes", query: ["limit": "100"]).fetchEvery(env.api) }
                let matches = read.rows.filter { $0.recordID == shown }
                if matches.count > 1 {
                    result = .unknown("The list named this mailbox more than once, so it couldn't be read.")
                } else if let row = matches.first {
                    if row.text("domain_id") != domainID || row.text("email").lowercased() != address {
                        result = .gone
                    } else {
                        current = row
                        result = row.text("action_required") == "microsoft_consent" ? .waiting : .cleared
                    }
                } else {
                    result = read.complete ? .gone : .unknown("Not every mailbox could be read, so this one wasn't found.")
                }
            } catch is CancellationError {
                return
            } catch {
                result = .unknown("Couldn't check this mailbox: \(error.localizedDescription)")
            }
            // A newer read or a changed member, workspace or sign-in drops this answer.
            guard mine == checkRun, shown == id else { return }
            guard await scope.stillCurrent(env), mine == checkRun, StoreFlowScope.key(env.session) == asked else {
                if mine == checkRun { consentCheck = .inaccessible }
                return
            }
            if let current { adopt(current, since: revision) }
            consentCheck = result
            if result == .waiting { consentDone = false }
        }
    }

    /// Takes the server's record; after a local save only its status fields, so a newer name or photo stays.
    private func adopt(_ row: WorkspaceDocument, since revision: Int) {
        guard revision != localRevision else { mailbox = row; return }
        var merged = mailbox
        for key in ["status", "connect_state", "action_required", "action_reason", "failure_reason", "email_account_id", "paused", "is_admin"] {
            merged[key] = row[key] ?? .null
        }
        mailbox = merged
    }

    private var senderName: String {
        [mailbox.text("first_name"), mailbox.text("last_name")].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func state(_ mailbox: WorkspaceDocument) -> String {
        if mailbox.text("action_required") == "microsoft_consent" { return "Needs approval" }
        if !mailbox.text("cancels_at").isEmpty, mailbox.text("status") == "active" { return "Ending" }
        switch mailbox.text("connect_state") {
        case "connected": return mailbox.text("status", "active")
        case "failed": return "Connect failed"
        case "waiting", "connecting": return "Connecting"
        default: return mailbox.text("status", "unknown")
        }
    }

    static func stateTone(_ mailbox: WorkspaceDocument) -> Color {
        switch state(mailbox) {
        case "Needs approval", "Ending", "Connecting": WTheme.warning
        case "Connect failed": WTheme.negative
        default: StoreText.tone(mailbox.text("status"))
        }
    }

    static func consentReason(_ reason: String) -> String {
        switch reason {
        case "mfa_required": "The admin mailbox has multi-factor sign-in, so Warmbly couldn't approve itself. The administrator approves once."
        case "wrong_password": "The admin mailbox's password changed, so Warmbly couldn't approve itself. The administrator approves once."
        case "not_admin": "The admin mailbox isn't a Microsoft 365 administrator any more. An administrator approves once."
        case "wrong_tenant": "The domain belongs to another Microsoft 365 organization. Its administrator approves once."
        case "sign_in_blocked": "Microsoft blocked the admin mailbox's sign-in. An administrator approves once."
        default: "Microsoft 365 needs its administrator to approve Warmbly once before this mailbox connects."
        }
    }
}

private struct StoreMailboxRenameView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let mailbox: WorkspaceDocument
    let saved: (WorkspaceDocument) -> Void
    @State private var first: String
    @State private var last: String

    init(mailbox: WorkspaceDocument, saved: @escaping (WorkspaceDocument) -> Void) {
        self.mailbox = mailbox
        self.saved = saved
        _first = State(initialValue: mailbox.text("first_name"))
        _last = State(initialValue: mailbox.text("last_name"))
    }

    var body: some View {
        WorkspaceEditor("Sender name", valid: !first.trimmedField.isEmpty
                        && (first.trimmedField != mailbox.text("first_name") || last.trimmedField != mailbox.text("last_name"))) {
            var patch: WorkspaceDocument = [:]
            if first.trimmedField != mailbox.text("first_name") { patch["first_name"] = .string(first.trimmedField) }
            if last.trimmedField != mailbox.text("last_name") { patch["last_name"] = .string(last.trimmedField) }
            let updated = try await env.api.change(.patch, "store/mailboxes/\(mailbox.recordID)", patch).record
            if !updated.isEmpty { saved(updated) }
        } content: {
            Section {
                TextField("First name", text: $first).textContentType(.givenName)
                TextField("Last name", text: $last).textContentType(.familyName)
            } footer: {
                Text("Recipients see this name. It's also changed at \(StoreText.provider(mailbox.text("provider"))).")
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .storeWorkspaceBound()
    }
}

// MARK: - One-time sign-in

/// A sign-in shown once; it lives only in the sheet's state and is dropped when the sheet closes.
struct StoreSignInSecret: Identifiable {
    let id = UUID()
    let document: WorkspaceDocument
    /// The purchased mailbox it was requested for.
    var mailboxID = ""
    var admin = false
    var provider = ""
}

private struct StoreSignInSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let secret: StoreSignInSecret
    @State private var revealed = false
    @State private var opened: String?
    @State private var apiIdentity: Int?
    @State private var confirmFile = false
    @State private var exportRequest: ProtectedExportRequest?
    @State private var fileNote: String?

    /// Member, server, workspace, role and record; a change ends the sheet and anything it started.
    private var scope: String {
        guard let owner = env.session.workspaceOwner, StoreAccess(env.session).manage, !secret.mailboxID.isEmpty else { return "" }
        return [owner.userID, owner.orgID, APIClient.originKey(), env.session.shellIdentity, secret.mailboxID, secret.id.uuidString]
            .joined(separator: "|")
    }

    private var ownScope: Bool { opened != nil && opened == scope && !scope.isEmpty }

    var body: some View {
        let s = secret.document
        List {
            Section {
                StoreCopyRow(label: "Address", value: s.text("email"), secret: true, monospaced: false)
                if !s.text("username").isEmpty, s.text("username") != s.text("email") {
                    StoreCopyRow(label: "Username", value: s.text("username"), secret: true)
                }
                passwordRow(s.text("password"), label: "Password")
                if let login = URL(string: s.text("login_url")), login.scheme == "https" {
                    Link(destination: login) { Label("Open the sign-in page", systemImage: "safari") }
                        .frame(minHeight: 44)
                }
                if let console = URL(string: s.text("admin_console_url")), console.scheme == "https" {
                    Link(destination: console) { Label("Open the admin console", systemImage: "gearshape.2") }
                        .frame(minHeight: 44)
                }
            } footer: {
                Text("Copied values stay on this device and clear from the clipboard after a minute.")
            }
            if !s.text("totp_secret").isEmpty || !s.text("totp_code").isEmpty {
                Section {
                    StoreTOTPCodeRow(key: s.text("totp_secret"), serverCode: s.text("totp_code"), serverExpiry: s.text("totp_expires_at"))
                    if !s.text("totp_secret").isEmpty { passwordRow(s.text("totp_secret"), label: "Authenticator key") }
                } header: {
                    Text("2-Step Verification")
                } footer: {
                    Text("Any authenticator app gives the same codes from this key.")
                }
            }
            if !s.text("app_password").isEmpty || !s.object("imap").isEmpty || !s.object("smtp").isEmpty {
                Section("Mail apps") {
                    if !s.text("app_password").isEmpty { passwordRow(s.text("app_password"), label: "App password for IMAP and SMTP") }
                    server("IMAP", s.object("imap"))
                    server("SMTP", s.object("smtp"))
                }
            }
            Section {
                Button("Save sign-in file", systemImage: "square.and.arrow.down") { confirmFile = true }
                    .frame(minHeight: 44)
                    .disabled(!ownScope || exportRequest != nil)
                if !ownScope {
                    Text("Your access or workspace changed, so this sign-in can't be saved here.")
                        .font(.caption).foregroundStyle(WTheme.inkSecondary)
                } else if let fileNote {
                    Text(fileNote).font(.caption).foregroundStyle(WTheme.inkSecondary)
                }
            } header: {
                Text("Keep a copy")
            } footer: {
                Text("A CSV of this one mailbox, saved only where you pick in Files. Nothing is kept in the app.")
            }
        }
        .privacySensitive()
        .task { apiIdentity = await env.api.identity }
        .onAppear { if opened == nil { opened = scope } }
        .onChange(of: scope) { if !ownScope { exportRequest = nil; confirmFile = false; dismiss() } }
        .onChange(of: scenePhase) { if scenePhase != .active { revealed = false } }
        .confirmationDialog(secret.admin ? "Save the admin sign-in to a file?" : "Save this sign-in to a file?",
                            isPresented: $confirmFile, titleVisibility: .visible) {
            Button("Choose where to save") { saveFile() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(fileWarning)
        }
        .protectedExport($exportRequest, scope: ownScope ? opened : nil) { outcome in
            switch outcome {
            case .saved: fileNote = "Saved to the place you picked. Keep it private and delete it when you're done."
            case .cancelled: fileNote = "Not saved. No file was made."
            case .abandoned: fileNote = nil
            case .failed: fileNote = "The file couldn't be made on this device. Nothing was saved."
            }
        }
        // Hidden in the app switcher and while another app is in front.
        .overlay {
            if scenePhase != .active {
                ContentUnavailableView("Hidden", systemImage: "eye.slash", description: Text("Return to the app to see the sign-in."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(WTheme.groupedPage)
            }
        }
        .navigationTitle("Sign-in")
        .storeWorkspaceBound()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }

    private var fileWarning: String {
        var parts = ["The file holds this mailbox's sign-in in plain text, including the password and any authenticator key. Anyone with it can sign in to the mailbox."]
        if secret.admin {
            parts.append("This is the domain's admin account, so the file also opens the whole \(secret.provider.isEmpty ? "" : secret.provider + " ")organization for the domain.")
        }
        if StoreSignInCSV.formulaLike(secret.document) {
            parts.append("Some values start with a character a spreadsheet may run as a formula. They're saved exactly; import the file as text.")
        }
        parts.append("Save it only somewhere private.")
        return parts.joined(separator: "\n\n")
    }

    private func saveFile() {
        confirmFile = false
        guard ownScope, let opened, let apiIdentity else { return }
        let document = secret.document
        Task {
            // Made only for the sign-in, server, workspace and role it was shown under.
            guard await env.api.identity == apiIdentity, ownScope, self.opened == opened else { return }
            exportRequest = ProtectedExportRequest(filename: StoreSignInCSV.filename, data: StoreSignInCSV.data(document), scope: opened)
        }
    }

    @ViewBuilder private func passwordRow(_ value: String, label: String) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(WTheme.inkSecondary)
                Text(revealed ? value : String(repeating: "•", count: min(max(value.count, 8), 16)))
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button {
                revealed.toggle()
            } label: {
                Image(systemName: revealed ? "eye.slash" : "eye").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(revealed ? "Hide \(label)" : "Show \(label)")
            StoreCopyButton(label: label, value: value, secret: true)
        }
        .privacySensitive()
    }

    @ViewBuilder private func server(_ name: String, _ server: WorkspaceDocument) -> some View {
        if !server.text("host").isEmpty {
            StoreCopyRow(label: "\(name) server, port \(server.text("port")), \(server.text("security").uppercased())", value: server.text("host"))
        }
    }
}

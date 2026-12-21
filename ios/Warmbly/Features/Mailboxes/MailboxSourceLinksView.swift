import SwiftUI

// MARK: - Sign-in links (`/emails/connect/links`)

/// Single-use links a mailbox owner opens to sign in to Google or Microsoft and connect one mailbox.
struct MailboxSigninLinksView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var creating = false
    /// Held only until the form closes, then shown once and dropped.
    @State private var reveal = MailboxLinkReveal()

    struct CreatedLink: Identifiable {
        let id = UUID()
        let url: String
    }

    var body: some View {
        WorkspaceScreen("Sign-in links", WorkspaceQuery("emails/connect/links", query: ["limit": "50"])) {
            Section {
                if env.session.canAct(.manageEmails) {
                    Button {
                        reveal.open(env.session)
                        creating = true
                    } label: {
                        Label("New sign-in link", systemImage: "plus.circle")
                    }
                    .frame(minHeight: 44)
                }
            } footer: {
                Text("The owner signs in on the provider's own page; their password never reaches Warmbly. Each link connects one mailbox.")
            }
        } content: { page, _ in
            Section("Links") {
                WorkspaceRows(page.rows, empty: "No sign-in links yet.") { link in
                    NavigationLink {
                        MailboxSigninLinkDetail(link: link)
                    } label: {
                        HStack {
                            WorkspaceRow(link.text("email", "Any \(MailboxSourceText.provider(link.text("provider"))) mailbox"),
                                         subtitle(link), symbol: link.text("provider") == "gmail" ? "g.circle" : "m.circle")
                            MailboxSourceStatus(status: link.text("status"))
                        }
                    }
                }
            }
        }
        .boundToWorkspace()
        .sheet(isPresented: $creating, onDismiss: { reveal.reveal(env.session) }) {
            NavigationStack {
                MailboxSigninLinkForm { url in reveal.created(url, env.session) }
            }
        }
        .sheet(item: $reveal.shown) { link in
            MailboxOneTimeLinkSheet(title: "Sign-in link", url: link.url,
                                    note: "Send it to the mailbox owner. It works once.")
        }
        // A switch, sign-out or access change drops the form and any URL not yet shown.
        .onChange(of: env.session.shellIdentity) { if !reveal.recheck(env.session) { creating = false } }
    }

    private func subtitle(_ link: WorkspaceDocument) -> String {
        let provider = MailboxSourceText.provider(link.text("provider"))
        switch link.text("status") {
        case "connected": return "\(provider), connected \(MailboxSourceText.when(link.text("completed_at")))"
        case "pending", "connecting": return "\(provider), expires \(MailboxSourceText.when(link.text("expires_at")))"
        default: return provider
        }
    }
}

/// A one-time URL kept only for the member, workspace and access the form was opened under.
@MainActor
struct MailboxLinkReveal {
    private var opened: WorkspaceAsk<Void>?
    private var pending: String?
    var shown: MailboxSigninLinksView.CreatedLink?

    mutating func open(_ session: SessionStore) {
        opened = WorkspaceAsk((), message: "", session: session)
        pending = nil
    }

    private func holds(_ session: SessionStore) -> Bool {
        opened?.current(session) == true && session.can(.manageEmails)
    }

    mutating func created(_ url: String, _ session: SessionStore) {
        if holds(session) { pending = url }
    }

    mutating func reveal(_ session: SessionStore) {
        defer { pending = nil }
        guard let url = pending, holds(session) else { return }
        shown = .init(url: url)
    }

    /// Drops what was held when the scope moved; returns whether it still holds.
    mutating func recheck(_ session: SessionStore) -> Bool {
        guard !holds(session) else { return true }
        pending = nil
        shown = nil
        return false
    }
}

/// The member, workspace, access, sign-in and link a detail read or revoke was made for; an answer under any other is dropped.
private struct MailboxLinkScope: Equatable {
    let owner: WorkspaceOwner
    let access: String
    let identity: Int
    let linkID: String

    /// The scope open now, or nil when no workspace is open or the member cannot reach links.
    @MainActor static func current(_ env: AppEnvironment, linkID: String) async -> MailboxLinkScope? {
        let session = env.session
        guard !linkID.isEmpty, session.can(.manageEmails), !session.isSwitchingOrganization,
              let owner = session.workspaceOwner else { return nil }
        let scope = MailboxLinkScope(owner: owner, access: session.shellIdentity, identity: await env.api.identity, linkID: linkID)
        return await scope.holds(env) ? scope : nil
    }

    /// Whether the member, workspace, access and sign-in it was made under are still the ones open.
    @MainActor func holds(_ env: AppEnvironment) async -> Bool {
        guard await env.api.identity == identity else { return false }
        let session = env.session
        return session.can(.manageEmails) && !session.isSwitchingOrganization
            && session.workspaceOwner == owner && session.shellIdentity == access
    }

    /// Runs requests bound to this member, workspace and sign-in, so none goes out under another.
    @MainActor func run<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await WorkspaceContext.$identity.withValue(identity) {
            try await WorkspaceContext.$owner.withValue(owner) { try await body() }
        }
    }

    /// The server no longer shows this link to this member: deleted, or access was withdrawn.
    static func refused(_ error: Error) -> Bool {
        if case let APIError.server(status, _) = error { return status == 403 || status == 404 }
        return false
    }
}

/// Shown in place of a link the server refused or no longer has.
private struct MailboxLinkUnavailable: View {
    var body: some View {
        ContentUnavailableView("Link unavailable", systemImage: "link",
                               description: Text("This link was removed, or you can no longer see it in this workspace."))
    }
}

private struct MailboxSigninLinkDetail: View {
    @Environment(AppEnvironment.self) private var env
    @State private var link: WorkspaceDocument
    private let linkID: String
    /// Bumped by every read and revoke; only the latest one's answer is applied.
    @State private var epoch = 0
    @State private var gone = false
    @State private var revoked = false
    @State private var notice: String?

    init(link: WorkspaceDocument) {
        _link = State(initialValue: link)
        linkID = link.recordID
    }

    private var revocable: Bool { !revoked && ["pending", "connecting"].contains(link.text("status")) }

    var body: some View {
        if gone || !env.session.can(.manageEmails) {
            MailboxLinkUnavailable()
                .navigationTitle("Sign-in link")
                .navigationBarTitleDisplayMode(.inline)
                .boundToWorkspace()
        } else {
            details
        }
    }

    private var details: some View {
        List {
            if let notice {
                Section {
                    Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await reload() } }
                }
            }
            Section {
                LabeledContent("Status") { MailboxSourceStatus(status: link.text("status")) }
                LabeledContent("Provider", value: MailboxSourceText.provider(link.text("provider")))
                if !link.text("email").isEmpty { LabeledContent("Mailbox", value: link.text("email")) }
                LabeledContent("Created", value: MailboxSourceText.when(link.text("created_at")))
                LabeledContent(revocable ? "Expires" : "Expired or closed", value: MailboxSourceText.when(link.text("expires_at")))
                if !link.text("completed_at").isEmpty {
                    LabeledContent("Connected", value: MailboxSourceText.when(link.text("completed_at")))
                }
                if !link.text("error_code").isEmpty {
                    LabeledContent("Problem", value: link.text("error_code").workspaceLabel)
                }
            }
            let warmup = link.object("warmup")
            if warmup.flag("enabled") {
                Section("Warmup when it connects") {
                    WorkspaceFacts(record: warmup, keys: ["start", "max", "increase", "reply_rate"])
                }
            }
            if revocable, env.session.canAct(.manageEmails) {
                Section {
                    WorkspaceButton("Revoke link", symbol: "xmark.octagon", destructive: true,
                                    confirmation: "Revoke this link? Whoever has it can no longer connect a mailbox with it.") {
                        try await revoke()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Sign-in link")
        .navigationBarTitleDisplayMode(.inline)
        .boundToWorkspace()
        .refreshable { await reload() }
    }

    /// GET /emails/connect/links/:id, applied only for the scope and link it was asked for.
    @MainActor
    private func reload() async {
        epoch += 1
        let started = epoch
        guard let scope = await MailboxLinkScope.current(env, linkID: linkID) else { return }
        do {
            let fresh: WorkspaceValue = try await scope.run { try await env.api.get("emails/connect/links/\(scope.linkID)") }
            guard started == epoch, await scope.holds(env), started == epoch else { return }
            let record = fresh.record
            guard record.recordID == scope.linkID else {
                notice = "Couldn't refresh this link. Showing what was loaded before."
                return
            }
            // A read the server answered before the revoke landed never brings the link back.
            if revoked, ["pending", "connecting"].contains(record.text("status")) { return }
            link = record
            notice = nil
        } catch is CancellationError {
            return
        } catch {
            guard started == epoch, await scope.holds(env), started == epoch else { return }
            if MailboxLinkScope.refused(error) {
                gone = true
                notice = nil
            } else {
                notice = "Couldn't refresh this link: \(error.localizedDescription)"
            }
        }
    }

    /// DELETE /emails/connect/links/:id, which answers with the link as it now stands.
    @MainActor
    private func revoke() async throws {
        epoch += 1
        guard let scope = await MailboxLinkScope.current(env, linkID: linkID) else {
            throw WorkspaceIssue(WorkspaceAsk<Void>.outdated)
        }
        do {
            let result = try await scope.run { try await env.api.change(.delete, "emails/connect/links/\(scope.linkID)") }
            epoch += 1
            guard await scope.holds(env) else { return }
            revoked = true
            notice = nil
            if result.record.recordID == scope.linkID { link = result.record } else { await reload() }
        } catch where MailboxLinkScope.refused(error) {
            epoch += 1
            if await scope.holds(env) { gone = true }
        }
    }
}

private struct MailboxSigninLinkForm: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let created: (String) -> Void
    @State private var provider = "gmail"
    @State private var email = ""
    @State private var hours = 72
    @State private var warmup = true
    @State private var start = MailboxImportWarmup.suggested.start
    @State private var max = MailboxImportWarmup.suggested.max
    @State private var increase = MailboxImportWarmup.suggested.increase
    @State private var replyRate = MailboxImportWarmup.suggested.replyRate

    private var emailValid: Bool {
        let value = email.trimmedField
        return value.isEmpty || (value.count <= 320 && value.contains("@") && !value.contains(" ") && value.split(separator: "@").count == 2)
    }

    var body: some View {
        WorkspaceEditor("New sign-in link", submit: "Create", valid: emailValid && start <= max) {
            var body: WorkspaceDocument = ["provider": .string(provider), "expires_in_hours": .integer(hours)]
            if !email.trimmedField.isEmpty { body["email"] = .string(email.trimmedField) }
            body["warmup"] = warmup
                ? .object(["enabled": .bool(true), "start": .integer(start), "max": .integer(max),
                           "increase": .integer(increase), "reply_rate": .integer(replyRate)])
                : .object(["enabled": .bool(false)])
            let result = try await env.api.change(.post, "emails/connect/links", body)
            let url = result.record.text("url")
            guard !url.isEmpty else { throw WorkspaceIssue("The link was made, but the server didn't return its address.") }
            created(url)
        } content: {
            Section {
                Picker("Provider", selection: $provider) {
                    Text("Google").tag("gmail")
                    Text("Microsoft").tag("outlook")
                }
                .pickerStyle(.segmented)
                TextField("Mailbox address (optional)", text: $email)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Stepper(value: $hours, in: 1 ... 168) {
                    LabeledContent("Expires after", value: hours % 24 == 0 ? "\(hours / 24) \(hours == 24 ? "day" : "days")" : "\(hours) hours")
                }
            } footer: {
                Text(emailValid ? "With an address, only that mailbox can sign in through the link." : "Enter a single email address, or leave it empty.")
                    .foregroundStyle(emailValid ? WTheme.inkSecondary : WTheme.negative)
            }
            Section {
                Toggle("Start warmup when it connects", isOn: $warmup)
                if warmup {
                    Stepper("Start: \(start) a day", value: $start, in: 1 ... 100)
                    Stepper("Maximum: \(max) a day", value: $max, in: 1 ... 100)
                    Stepper("Daily increase: \(increase)", value: $increase, in: 1 ... 100)
                    Stepper("Reply rate: \(replyRate)%", value: $replyRate, in: 1 ... 100)
                    if start > max {
                        Text("The start can't be higher than the maximum.").foregroundStyle(WTheme.negative)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
    }
}

// MARK: - Client connect links (`/emails/client-links`)

/// Links a client opens to connect several mailboxes into this workspace without an account.
struct MailboxClientLinksView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var creating = false
    @State private var reveal = MailboxLinkReveal()

    var body: some View {
        WorkspaceScreen("Client connect links", WorkspaceQuery("emails/client-links", query: ["limit": "50"])) {
            if env.session.canAct(.manageEmails) {
                Section {
                    Button {
                        reveal.open(env.session)
                        creating = true
                    } label: {
                        Label("New client link", systemImage: "plus.circle")
                    }
                    .frame(minHeight: 44)
                } footer: {
                    Text("A client connects mailboxes with Google, Microsoft, a password or a vendor account. Each link has a mailbox limit and an end date.")
                }
            }
        } content: { page, _ in
            Section("Links") {
                WorkspaceRows(page.rows, empty: "No client links yet.") { link in
                    NavigationLink {
                        MailboxClientLinkDetail(link: link)
                    } label: {
                        HStack {
                            WorkspaceRow(link.text("label", "Client link"),
                                         "\(link.int("mailboxes_connected")) of \(link.int("max_mailboxes")) used, "
                                            + (link.text("status") == "active"
                                               ? "ends \(MailboxSourceText.when(link.text("expires_at")))"
                                               : "last used \(MailboxSourceText.when(link.text("last_used_at")).isEmpty ? "never" : MailboxSourceText.when(link.text("last_used_at")))"),
                                         symbol: "person.2")
                            MailboxSourceStatus(status: link.text("status"))
                        }
                    }
                }
            }
        }
        .boundToWorkspace()
        .sheet(isPresented: $creating, onDismiss: { reveal.reveal(env.session) }) {
            NavigationStack {
                MailboxClientLinkForm { url in reveal.created(url, env.session) }
            }
        }
        .sheet(item: $reveal.shown) { link in
            MailboxOneTimeLinkSheet(title: "Client link", url: link.url,
                                    note: "Send it to your client. They can connect mailboxes up to the limit until it ends.")
        }
        .onChange(of: env.session.shellIdentity) { if !reveal.recheck(env.session) { creating = false } }
    }
}

private struct MailboxClientLinkDetail: View {
    @Environment(AppEnvironment.self) private var env
    @State private var link: WorkspaceDocument
    private let linkID: String
    @State private var uses: [WorkspaceDocument]?
    @State private var usesIssue: String?
    /// Bumped by every read and revoke; only the latest one's answer is applied.
    @State private var epoch = 0
    @State private var gone = false
    @State private var revoked = false

    init(link: WorkspaceDocument) {
        _link = State(initialValue: link)
        linkID = link.recordID
    }

    var body: some View {
        if gone || !env.session.can(.manageEmails) {
            MailboxLinkUnavailable()
                .navigationTitle("Client link")
                .navigationBarTitleDisplayMode(.inline)
                .boundToWorkspace()
        } else {
            details
        }
    }

    private var details: some View {
        List {
            Section {
                LabeledContent("Status") { MailboxSourceStatus(status: link.text("status")) }
                LabeledContent("Mailboxes", value: "\(link.int("mailboxes_connected")) of \(link.int("max_mailboxes"))")
                ProgressView(value: Double(link.int("mailboxes_connected")), total: Double(Swift.max(1, link.int("max_mailboxes"))))
                LabeledContent("Ways in", value: link.strings("allowed_providers").map(MailboxSourceText.provider).joined(separator: ", "))
                LabeledContent("Warmup", value: link.flag("warmup") ? "Starts on each" : "Off")
                if !link.strings("tag_ids").isEmpty { LabeledContent("Tags", value: "\(link.strings("tag_ids").count)") }
                LabeledContent("Created", value: MailboxSourceText.when(link.text("created_at")))
                LabeledContent(link.text("status") == "active" ? "Ends" : "Ended", value: MailboxSourceText.when(link.text("expires_at")))
                if !link.text("revoked_at").isEmpty {
                    LabeledContent("Revoked", value: MailboxSourceText.when(link.text("revoked_at")))
                }
            }
            Section("Connected through this link") {
                if let usesIssue {
                    Label(usesIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await loadUses() } }
                } else if let uses {
                    WorkspaceRows(uses, empty: "Nothing connected yet.") { use in
                        WorkspaceRow(use.text("email"), "\(MailboxSourceText.provider(use.text("provider"))), \(MailboxSourceText.when(use.text("connected_at")))",
                                     symbol: "envelope")
                    }
                } else {
                    ProgressView()
                }
            }
            if !revoked, link.text("status") == "active", env.session.canAct(.manageEmails) {
                Section {
                    WorkspaceButton("Revoke link", symbol: "xmark.octagon", destructive: true,
                                    confirmation: "Revoke this link? Mailboxes it connected stay connected; nobody can connect more with it.") {
                        try await revoke()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(link.text("label", "Client link"))
        .navigationBarTitleDisplayMode(.inline)
        .boundToWorkspace()
        .task { await loadUses() }
        .refreshable { await loadUses() }
    }

    /// GET /emails/client-links/:id/uses, applied only for the scope and link it was asked for.
    @MainActor
    private func loadUses() async {
        epoch += 1
        let started = epoch
        guard let scope = await MailboxLinkScope.current(env, linkID: linkID) else { return }
        do {
            let page = try await scope.run { try await WorkspaceQuery("emails/client-links/\(scope.linkID)/uses").fetch(env.api) }
            guard started == epoch, await scope.holds(env), started == epoch else { return }
            uses = page.rows
            usesIssue = nil
        } catch is CancellationError {
            return
        } catch {
            guard started == epoch, await scope.holds(env), started == epoch else { return }
            if MailboxLinkScope.refused(error) {
                gone = true
                usesIssue = nil
            } else {
                usesIssue = "Couldn't load what this link connected: \(error.localizedDescription)"
            }
        }
    }

    /// POST /emails/client-links/:id/revoke, which answers with the link as it now stands.
    @MainActor
    private func revoke() async throws {
        epoch += 1
        guard let scope = await MailboxLinkScope.current(env, linkID: linkID) else {
            throw WorkspaceIssue(WorkspaceAsk<Void>.outdated)
        }
        do {
            let result = try await scope.run { try await env.api.change(.post, "emails/client-links/\(scope.linkID)/revoke") }
            epoch += 1
            guard await scope.holds(env) else { return }
            revoked = true
            if result.record.recordID == scope.linkID { link = result.record }
            await loadUses()
        } catch where MailboxLinkScope.refused(error) {
            epoch += 1
            if await scope.holds(env) { gone = true }
        }
    }
}

private struct MailboxClientLinkForm: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let created: (String) -> Void
    @State private var label = ""
    @State private var providers: [String] = ["gmail", "outlook", "smtp_imap", "vendor"]
    @State private var maxMailboxes = 10
    @State private var days = 7
    @State private var tags: [String] = []
    @State private var warmup = true

    private static let ways: [(String, String)] = [
        ("gmail", "Google"), ("outlook", "Microsoft"), ("smtp_imap", "IMAP and SMTP"), ("vendor", "Inbox vendor account"),
    ]

    private var valid: Bool { !label.trimmedField.isEmpty && label.count <= 100 && !providers.isEmpty && tags.count <= 20 }

    var body: some View {
        WorkspaceEditor("New client link", submit: "Create", valid: valid) {
            let body: WorkspaceDocument = [
                "label": .string(label.trimmedField),
                "providers": .strings(providers),
                "max_mailboxes": .integer(maxMailboxes),
                "expires_in_days": .integer(days),
                "tag_ids": .strings(tags),
                "warmup": .bool(warmup),
            ]
            let result = try await env.api.change(.post, "emails/client-links", body)
            let url = result.record.text("url")
            guard !url.isEmpty else { throw WorkspaceIssue("The link was made, but the server didn't return its address.") }
            created(url)
        } content: {
            Section {
                TextField("Label, such as the client's name", text: $label)
            } footer: {
                Text("Shown to the client on the connect page. Names only; no links or addresses.")
            }
            Section("Ways in") {
                ForEach(Self.ways, id: \.0) { id, title in
                    Toggle(title, isOn: Binding(
                        get: { providers.contains(id) },
                        set: { on in
                            providers.removeAll { $0 == id }
                            if on { providers.append(id) }
                        }
                    ))
                }
                if providers.isEmpty { Text("Choose at least one.").foregroundStyle(WTheme.negative) }
            }
            Section {
                Stepper("Up to \(MailboxSourceText.mailboxes(maxMailboxes))", value: $maxMailboxes, in: 1 ... 500)
                Stepper("Open for \(days) \(days == 1 ? "day" : "days")", value: $days, in: 1 ... 90)
                WorkspaceSelection(title: "Tags", source: .tags, multiple: true, selected: $tags)
                Toggle("Start warmup on each mailbox", isOn: $warmup)
            } footer: {
                Text("Connected mailboxes count toward your workspace's mailbox allowance like any other.")
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
    }
}

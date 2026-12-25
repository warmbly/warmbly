import SwiftUI

// Import history (`/emails/imports`) with its rows and follow-ups: fix, retry, cancel, dismiss.

/// One import in a list: where it came from, how far it got.
struct MailboxImportSummaryRow: View {
    let record: WorkspaceDocument

    var body: some View {
        let counts = record.object("counts")
        let done = ["connected", "updated"].reduce(0) { $0 + counts.int($1) }
        let problems = counts.int("failed") + counts.int("needs_signin")
        HStack {
            WorkspaceRow(MailboxImportText.title(record),
                         "\(done) of \(record.int("total")) connected"
                            + (problems > 0 ? ", \(problems) need attention" : "")
                            + ", \(MailboxSourceText.when(record.text("created_at")))",
                         symbol: MailboxImportText.symbol(record), color: problems > 0 ? WTheme.warning : WTheme.accentDeep)
            MailboxSourceStatus(status: record.text("status"))
        }
    }
}

enum MailboxImportText {
    static func title(_ record: WorkspaceDocument) -> String {
        if !record.text("filename").isEmpty { return record.text("filename") }
        if !record.text("vendor").isEmpty { return MailboxSourceText.vendorName(record.text("vendor")) }
        switch record.text("source") {
        case "grant": return "Domain grant"
        case "paste", "text": return "Pasted list"
        default: return record.text("source", "Import").workspaceLabel
        }
    }

    static func symbol(_ record: WorkspaceDocument) -> String {
        if !record.text("vendor").isEmpty { return "shippingbox" }
        return record.text("source") == "grant" ? "building.columns" : "doc.text"
    }

    /// Uploaded columns that may carry a credential never show on screen.
    static func isSecret(_ key: String) -> Bool {
        let key = key.lowercased()
        return key.contains("password") || key.contains("secret") || key.contains("token") || key.contains("key")
    }
}

/// Every import in the workspace, newest first.
struct MailboxImportsView: View {
    var body: some View {
        WorkspaceScreen("Imports", WorkspaceQuery("emails/imports", query: ["limit": "25"])) { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "No imports yet. Imports from files, vendors and domain grants show here.") { row in
                    NavigationLink {
                        MailboxImportDetailView(importID: row.recordID)
                    } label: {
                        MailboxImportSummaryRow(record: row)
                    }
                }
            } footer: {
                Text("Dismissed imports leave this list. Their mailboxes stay connected.")
            }
        }
        .boundToWorkspace()
    }
}

/// One import: live counts while it runs, its causes with their fixes, and what can be done next.
struct MailboxImportDetailView: View {
    let importID: String
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var record: WorkspaceDocument?
    @State private var issue: String?
    @State private var action = WorkspaceAction()
    @State private var retrying: RetryRequest?

    struct RetryRequest: Identifiable {
        let id = UUID()
        var cause: String?
        var title: String
        var google: Bool
    }

    private var canAct: Bool { env.session.canAct(.manageEmails) }

    var body: some View {
        List {
            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await load() } }
                }
            }
            if let record { content(record) }
        }
        .listStyle(.insetGrouped)
        .overlay { if record == nil, issue == nil { ProgressView() } }
        .navigationTitle(record.map(MailboxImportText.title) ?? "Import")
        .navigationBarTitleDisplayMode(.inline)
        .boundToWorkspace()
        .workspaceAction(action)
        .task(id: importID) { await follow() }
        .refreshable { await load() }
        .sheet(item: $retrying) { request in
            NavigationStack { MailboxImportRetryForm(importID: importID, request: request) { fresh in record = fresh } }
        }
    }

    @ViewBuilder private func content(_ record: WorkspaceDocument) -> some View {
        let counts = record.object("counts")
        let running = record.text("status") == "running"
        let total = Swift.max(1, record.int("total"))
        let finished = ["connected", "updated", "skipped", "failed", "needs_signin", "cancelled"].reduce(0) { $0 + counts.int($1) }

        Section {
            LabeledContent("Status") { MailboxSourceStatus(status: record.text("status")) }
            if running {
                ProgressView(value: Double(finished), total: Double(total)) {
                    Text("\(finished) of \(record.int("total")) done")
                }
            }
            LabeledContent("Started", value: MailboxSourceText.when(record.text("created_at")))
            if !record.text("finished_at").isEmpty {
                LabeledContent("Finished", value: MailboxSourceText.when(record.text("finished_at")))
            }
            if !record.text("credentials_expire_at").isEmpty, counts.int("failed") > 0 {
                LabeledContent("Uploaded passwords kept until", value: MailboxSourceText.when(record.text("credentials_expire_at")))
            }
            let authorizing = record.object("authorizing")
            if !authorizing.isEmpty {
                ForEach(authorizing.keys.sorted(), id: \.self) { provider in
                    LabeledContent("Authorizing at \(provider.workspaceLabel)", value: "\(authorizing.int(provider))")
                }
            }
        }

        Section("Rows") {
            ForEach([("connected", "Connected"), ("updated", "Updated"), ("skipped", "Skipped"), ("needs_signin", "Need sign-in"),
                     ("failed", "Failed"), ("queued", "Waiting"), ("running", "Working"), ("cancelled", "Cancelled")], id: \.0) { key, label in
                if counts.int(key) > 0 {
                    NavigationLink {
                        MailboxImportRowsView(importID: importID, statuses: [key], title: label)
                    } label: {
                        LabeledContent(label, value: "\(counts.int(key))")
                    }
                }
            }
            NavigationLink("Every row") { MailboxImportRowsView(importID: importID, statuses: [], title: "Rows") }
        }

        let causes = record.rows("causes")
        if !causes.isEmpty {
            Section {
                ForEach(WorkspaceKeyedRow.key(causes)) { item in
                    let cause = item.row
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(cause.text("title")) (\(cause.int("count")))").font(.body.weight(.medium))
                        Text(cause.text("fix")).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                        HStack(spacing: 16) {
                            NavigationLink("See rows") {
                                MailboxImportRowsView(importID: importID, statuses: ["failed", "needs_signin"],
                                                      cause: cause.text("cause"), title: cause.text("title"))
                            }
                            .buttonStyle(.borderless)
                            if canAct, cause.flag("retryable") {
                                Button("Retry these") {
                                    retrying = RetryRequest(cause: cause.text("cause"), title: cause.text("title"), google: cause.flag("google"))
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .font(.subheadline.weight(.medium))
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("What went wrong")
            }
        }

        // The import's answer doesn't say which domains it set up or what is live, so this only points to where each is checked.
        let added = counts.int("connected") + counts.int("updated")
        if canAct, added > 0 {
            Section {
                NavigationLink {
                    SendingDomainsView()
                } label: {
                    Label("Open Sending domains", systemImage: "globe")
                }
                .frame(minHeight: 44)
            } header: {
                Text("Domains")
            } footer: {
                Text("A domain these \(MailboxSourceText.mailboxes(added)) send from may still need DNS records, for authentication or for a tracking host or redirect chosen for the import. Sending domains checks each domain and lists any record to add; nothing changes until you act there.")
            }
        }

        if canAct {
            Section {
                if counts.int("failed") > 0 {
                    Button("Retry every failed row", systemImage: "arrow.clockwise") {
                        retrying = RetryRequest(cause: nil, title: "Every failed row", google: false)
                    }
                    .frame(minHeight: 44)
                    WorkspaceExport(title: "Save failed rows as CSV", path: "emails/imports/\(importID)/failed.csv",
                                    filename: "failed-mailboxes.csv")
                        .frame(minHeight: 44)
                }
                if running {
                    WorkspaceButton("Stop the import", symbol: "stop.circle", destructive: true,
                                    confirmation: "Stop this import? Rows not yet worked are cancelled; mailboxes already connected stay.") {
                        let fresh = try await env.api.change(.post, "emails/imports/\(importID)/cancel")
                        if !fresh.record.isEmpty { self.record = fresh.record }
                    }
                }
                WorkspaceButton("Dismiss from the list", symbol: "eye.slash", destructive: true,
                                confirmation: running
                                    ? "Dismiss this import? It stops first. Mailboxes already connected stay."
                                    : "Dismiss this import? Its mailboxes stay connected; the import leaves the list.") {
                    _ = try await env.api.change(.post, "emails/imports/\(importID)/dismiss")
                    dismiss()
                }
            } footer: {
                if counts.int("failed") > 0 {
                    Text("The CSV repeats every uploaded column, passwords included. Keep it somewhere private and delete it when you're done.")
                }
            }
        }
    }

    /// Loads, then follows a running import until it finishes or the screen closes.
    private func follow() async {
        await load()
        while !Task.isCancelled, record?.text("status") == "running" {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await load()
        }
    }

    private func load() async {
        do {
            let fresh: WorkspaceValue = try await env.api.get("emails/imports/\(importID)")
            record = fresh.record
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            issue = error.localizedDescription
        }
    }
}

/// Retries failed rows, all of them or one cause, optionally with one password for every row.
private struct MailboxImportRetryForm: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let importID: String
    let request: MailboxImportDetailView.RetryRequest
    let updated: (WorkspaceDocument) -> Void
    @State private var password = ""

    var body: some View {
        WorkspaceEditor("Retry", submit: "Retry", valid: password.count <= 1024) {
            var body: WorkspaceDocument = [:]
            if let cause = request.cause { body["cause"] = .string(cause) }
            if !password.isEmpty { body["password"] = .string(password) }
            let fresh = try await env.api.change(.post, "emails/imports/\(importID)/retry", body)
            password = ""
            if !fresh.record.isEmpty { updated(fresh.record) }
        } content: {
            Section {
                Text(request.title).font(.body.weight(.medium))
            } footer: {
                Text("Only failed rows are tried again, so nothing connects twice.")
            }
            Section {
                SecureField(request.google ? "App password (optional)" : "Password (optional)", text: $password)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } footer: {
                Text(request.google
                     ? "Google mailboxes need an app password, not the account password. Leave it empty to try the uploaded one again."
                     : "Leave it empty to try the uploaded password again. A password here replaces it on every retried row.")
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
}

/// An import's rows, filtered by status and cause, paged from the server.
struct MailboxImportRowsView: View {
    let importID: String
    let statuses: [String]
    var cause = ""
    let title: String
    @State private var fixing: WorkspaceDocument?

    private var query: WorkspaceQuery {
        var params = ["limit": "100"]
        if !statuses.isEmpty { params["status"] = statuses.joined(separator: ",") }
        if !cause.isEmpty { params["cause"] = cause }
        return WorkspaceQuery("emails/imports/\(importID)/rows", query: params)
    }

    var body: some View {
        WorkspaceScreen(title, query) { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "No rows here.") { row in
                    Button {
                        fixing = row
                    } label: {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.text("email", "Line \(row.int("line"))")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                                Text(rowSubtitle(row)).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                            }
                            Spacer()
                            MailboxSourceStatus(status: row.text("status"))
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .boundToWorkspace()
        .sheet(item: Binding(get: { fixing.map(RowRef.init) }, set: { fixing = $0?.row })) { ref in
            NavigationStack { MailboxImportRowView(importID: importID, row: ref.row) }
        }
    }

    private struct RowRef: Identifiable {
        let row: WorkspaceDocument
        var id: Int { row.int("line") }
    }

    private func rowSubtitle(_ row: WorkspaceDocument) -> String {
        let parts = ["Line \(row.int("line"))", row.text("mail_host"), row.text("message")].filter { !$0.isEmpty }
        return parts.joined(separator: ", ")
    }
}

/// One row: what was uploaded (credentials hidden), why it stands where it does, and a correction for a failed one.
private struct MailboxImportRowView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let importID: String
    let row: WorkspaceDocument

    @State private var password = ""
    @State private var appPassword = ""
    @State private var username = ""
    @State private var smtp = Leg()
    @State private var imap = Leg()

    struct Leg: Equatable {
        var host = ""
        var port = ""
        var security = ""
        var username = ""
        var password = ""

        var document: WorkspaceDocument? {
            var out: WorkspaceDocument = [:]
            if !host.trimmedField.isEmpty { out["host"] = .string(host.trimmedField) }
            if let n = Int(port.trimmedField) { out["port"] = .integer(n) }
            if !security.isEmpty { out["security"] = .string(security) }
            if !username.trimmedField.isEmpty { out["username"] = .string(username.trimmedField) }
            if !password.isEmpty { out["password"] = .string(password) }
            return out.isEmpty ? nil : out
        }

        var valid: Bool {
            let p = port.trimmedField
            return p.isEmpty || (Int(p).map { $0 > 0 && $0 < 65536 } ?? false)
        }
    }

    private var fixable: Bool { row.text("status") == "failed" && env.session.canAct(.manageEmails) }

    private var fix: WorkspaceDocument {
        var out: WorkspaceDocument = [:]
        if !password.isEmpty { out["password"] = .string(password) }
        if !appPassword.isEmpty { out["app_password"] = .string(appPassword) }
        if !username.trimmedField.isEmpty { out["username"] = .string(username.trimmedField) }
        if let doc = smtp.document { out["smtp"] = .object(doc) }
        if let doc = imap.document { out["imap"] = .object(doc) }
        return out
    }

    var body: some View {
        if fixable {
            WorkspaceEditor("Line \(row.int("line"))", submit: "Fix and retry", valid: !fix.isEmpty && smtp.valid && imap.valid) {
                _ = try await env.api.change(.patch, "emails/imports/\(importID)/rows/\(row.int("line"))", fix)
                password = ""; appPassword = ""; smtp.password = ""; imap.password = ""
            } content: {
                facts
                Section {
                    SecureField("Password", text: $password)
                    SecureField("App password", text: $appPassword)
                    TextField("Username", text: $username)
                } header: {
                    Text("Sign-in")
                } footer: {
                    Text("Fill only what changes; everything else keeps what was uploaded.")
                }
                legSection("Outgoing (SMTP)", $smtp, ports: ["465", "587"])
                legSection("Incoming (IMAP)", $imap, ports: ["993", "143"])
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        } else {
            Form { facts }
                .navigationTitle("Line \(row.int("line"))")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    @ViewBuilder private var facts: some View {
        Section {
            LabeledContent("Status") { MailboxSourceStatus(status: row.text("status")) }
            if !row.text("email").isEmpty { LabeledContent("Mailbox", value: row.text("email")) }
            if !row.text("mail_host").isEmpty { LabeledContent("Host", value: row.text("mail_host")) }
            if !row.text("message").isEmpty {
                Text(row.text("message")).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            }
        }
        let uploaded = row.object("fields").filter { !MailboxImportText.isSecret($0.key) && !$0.value.text.isEmpty }
        if !uploaded.isEmpty {
            Section("Uploaded") {
                ForEach(uploaded.keys.sorted(), id: \.self) { key in
                    LabeledContent(key.workspaceLabel, value: uploaded.text(key))
                }
            }
        }
    }

    private func legSection(_ title: String, _ leg: Binding<Leg>, ports: [String]) -> some View {
        Section(title) {
            TextField("Host", text: leg.host).keyboardType(.URL)
            TextField("Port (\(ports.joined(separator: " or ")))", text: leg.port).keyboardType(.numberPad)
            Picker("Security", selection: leg.security) {
                Text("Keep").tag("")
                Text("SSL/TLS").tag("ssl")
                Text("STARTTLS").tag("starttls")
            }
            TextField("Username", text: leg.username)
            SecureField("Password", text: leg.password)
            if !leg.wrappedValue.valid { Text("Enter a port between 1 and 65535.").foregroundStyle(WTheme.negative) }
        }
    }
}

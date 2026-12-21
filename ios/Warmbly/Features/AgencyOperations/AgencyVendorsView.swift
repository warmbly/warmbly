import SwiftUI

/// Agency-held inbox vendor accounts (keys never returned); owners and admins manage, staff hand one to a managed client.
struct AgencyVendorsView: View {
    let store: AgencyStore
    @State private var connecting = false

    var body: some View {
        WorkspaceScreen("Inbox vendor accounts", WorkspaceQuery("agency/\(store.agencyID)/vendors")) { page, _ in
            let catalog = AgencyVendorCatalog(page.root)
            Section {
                if store.canManage {
                    Button { connecting = true } label: { Label("Connect a vendor", systemImage: "plus") }
                        .disabled(catalog.keyed.isEmpty)
                        .sheet(isPresented: $connecting) {
                            NavigationStack { AgencyVendorForm(agencyID: store.agencyID, catalog: catalog, account: nil) }
                        }
                }
            } footer: {
                Text(store.canManage
                     ? "Bought mailboxes from Zapmail, InboxKit, Mailforge or another vendor? Connect the account once and use it in any client, with no key to paste in each workspace."
                     : "An owner or admin of the agency connects vendor accounts. You can hand one to a client where you manage mailboxes.")
            }
            Section("Accounts") {
                WorkspaceRows(page.rows, empty: "No vendor accounts yet.") { account in
                    NavigationLink {
                        AgencyVendorDetail(store: store, catalog: catalog, initial: account)
                    } label: {
                        AgencyVendorRow(account: account, catalog: catalog)
                    }
                }
            }
        }
    }
}

/// The vendors the server supports and what connecting each asks for.
struct AgencyVendorCatalog {
    struct Field: Identifiable {
        let key: String
        let label: String
        let secret: Bool
        let required: Bool
        let help: String
        var id: String { key }
    }

    struct Vendor: Identifiable {
        let id: String
        let label: String
        let keyHelpURL: String
        let fields: [Field]
        /// Connected by approving a link on the vendor's site; it takes no key, so the agency cannot hold it.
        let link: Bool
    }

    let vendors: [Vendor]

    init(_ root: WorkspaceDocument) {
        vendors = root.rows("catalog").map { row in
            Vendor(id: row.text("id"), label: row.text("label", row.text("id").workspaceLabel), keyHelpURL: row.text("key_help_url"),
                   fields: row.rows("fields").map {
                       Field(key: $0.text("key"), label: $0.text("label", $0.text("key").workspaceLabel),
                             secret: $0.flag("secret"), required: $0.flag("required"), help: $0.text("help"))
                   },
                   link: row.flag("link"))
        }
        .filter { !$0.id.isEmpty }
    }

    /// Vendors an agency can hold by key.
    var keyed: [Vendor] { vendors.filter { !$0.link && !$0.fields.isEmpty } }

    func vendor(_ id: String) -> Vendor? { vendors.first { $0.id == id } }
    func label(_ id: String) -> String { vendor(id)?.label ?? id.workspaceLabel }
}

private struct AgencyVendorRow: View {
    let account: WorkspaceDocument
    let catalog: AgencyVendorCatalog

    var body: some View {
        let clients = account.rows("clients")
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(account.text("label", catalog.label(account.text("vendor")))).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                Spacer()
                if account.text("status") == "invalid" { DevTag(text: "Key refused", color: WTheme.negative) }
            }
            Text(catalog.label(account.text("vendor"))).font(.caption).foregroundStyle(WTheme.inkSecondary)
            Text(clients.isEmpty
                 ? "Not used for a client yet"
                 : "\(AgencyOps.plural(account.int("mailboxes"), "mailbox", "mailboxes")) in \(clients.map { $0.text("name") }.joined(separator: ", "))")
                .font(.subheadline).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

private struct AgencyVendorDetail: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: AgencyStore
    let catalog: AgencyVendorCatalog
    @State private var account: WorkspaceDocument
    @State private var editing = false
    @State private var handing = false

    init(store: AgencyStore, catalog: AgencyVendorCatalog, initial: WorkspaceDocument) {
        self.store = store
        self.catalog = catalog
        _account = State(initialValue: initial)
    }

    private var invalid: Bool { account.text("status") == "invalid" }
    private var path: String { "agency/\(store.agencyID)/vendors/\(account.recordID)" }

    var body: some View {
        let clients = account.rows("clients")
        List {
            Section {
                LabeledContent("Vendor", value: catalog.label(account.text("vendor")))
                LabeledContent("Connected", value: account.devStamp("created_at"))
                LabeledContent("Mailboxes", value: account.int("mailboxes").formatted())
                if invalid {
                    Label(account.text("last_error", "The vendor no longer accepts this key."), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                }
            } footer: {
                Text("The key is stored encrypted and is never shown again. It is used only to list and connect the mailboxes picked for a client.")
            }
            Section {
                if clients.isEmpty { Text("Not used for a client yet.").foregroundStyle(.secondary) }
                ForEach(WorkspaceKeyedRow.key(clients)) { item in
                    let client = item.row
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(client.text("name", "Client")).foregroundStyle(WTheme.ink)
                            Spacer()
                            Text(client.flag("mailboxes_hidden") ? "Hidden" : AgencyOps.plural(client.int("mailboxes"), "mailbox", "mailboxes"))
                                .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                        }
                        if client.text("status") == "invalid" {
                            Text(client.text("last_error", "The vendor refused the key here."))
                                .font(.caption).foregroundStyle(WTheme.negative)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                Button { handing = true } label: { Label("Use in a client", systemImage: "plus") }
                    .disabled(invalid || store.mailboxManagedClients.isEmpty)
            } header: {
                Text("Clients")
            } footer: {
                if store.mailboxManagedClients.isEmpty {
                    Text("You don’t manage mailboxes in any of this agency’s clients, so you can’t hand this account to one.")
                } else if clients.contains(where: { $0.flag("mailboxes_hidden") }) {
                    Text("Counts leave out clients whose mailboxes you can’t list.")
                }
            }
            if store.canManage {
                Section {
                    Button { editing = true } label: { Label("Rename or update key", systemImage: "key") }
                    AgencyActionButton(title: "Remove", symbol: "trash", destructive: true,
                                       confirmation: "Remove \(account.text("label"))?",
                                       message: removalMessage) {
                        try await env.api.change(.delete, path)
                        dismiss()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(account.text("label", "Vendor account"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $editing) {
            NavigationStack {
                AgencyVendorForm(agencyID: store.agencyID, catalog: catalog, account: account) { account = $0 }
            }
        }
        .sheet(isPresented: $handing) {
            NavigationStack { AgencyVendorProvision(store: store, account: account) }
        }
    }

    private var removalMessage: String {
        let hidden = account.rows("clients").filter { $0.flag("mailboxes_hidden") }.count
        let also = hidden > 0 ? ", and those in \(AgencyOps.plural(hidden, "client", "clients")) whose mailboxes you can’t list," : ""
        return "The \(AgencyOps.plural(account.int("mailboxes"), "mailbox", "mailboxes")) it brought in\(also) stay connected. They stop picking up new passwords from \(catalog.label(account.text("vendor"))) on their own, and the key is forgotten in every client."
    }
}

/// Connects a new account, or renames one and optionally replaces its key in every client that uses it.
private struct AgencyVendorForm: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let agencyID: String
    let catalog: AgencyVendorCatalog
    let account: WorkspaceDocument?
    var saved: (WorkspaceDocument) -> Void = { _ in }
    @State private var vendorID = ""
    @State private var label = ""
    /// Typed key fields; never persisted, and gone when the sheet closes.
    @State private var fields: [String: String] = [:]
    @State private var action = WorkspaceAction()

    private var vendor: AgencyVendorCatalog.Vendor? { catalog.vendor(vendorID) }
    private var typed: Bool { fields.values.contains { !$0.trimmedField.isEmpty } }

    private var problem: String? {
        guard let vendor else { return "Pick the vendor you bought the mailboxes from." }
        if label.count > 80 { return "Keep the name to 80 characters." }
        if account == nil || typed, let missing = vendor.fields.first(where: { $0.required && (fields[$0.key] ?? "").trimmedField.isEmpty }) {
            return "Enter the \(missing.label.lowercased())."
        }
        if account != nil, !typed, label.trimmedField.isEmpty || label.trimmedField == account?.text("label") {
            return "Change the name or enter a new key."
        }
        return nil
    }

    var body: some View {
        Form {
            if account == nil {
                Section("Vendor") {
                    Picker("Vendor", selection: $vendorID) {
                        Text("Choose").tag("")
                        ForEach(catalog.keyed) { Text($0.label).tag($0.id) }
                    }
                    .onChange(of: vendorID) { fields = [:] }
                }
            }
            if let vendor {
                Section {
                    ForEach(vendor.fields) { field in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(field.label + (field.required && account == nil ? " *" : ""))
                                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                            let binding = Binding(get: { fields[field.key] ?? "" }, set: { fields[field.key] = $0 })
                            let prompt = account == nil ? field.label : "Leave empty to keep the current one"
                            Group {
                                if field.secret {
                                    SecureField(prompt, text: binding)
                                } else {
                                    TextField(prompt, text: binding)
                                }
                            }
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .privacySensitive(field.secret)
                            if !field.help.isEmpty {
                                Text(field.help).font(.caption).foregroundStyle(WTheme.inkSecondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text(account == nil ? "Key" : "Replace the key")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("The key is checked with \(vendor.label), stored encrypted and never shown again.\(account == nil ? "" : " A new key replaces the old one in every client that uses this account.")")
                        if let help = URL(string: vendor.keyHelpURL), vendor.keyHelpURL.hasPrefix("https://") {
                            Link("Where to find it", destination: help)
                        }
                    }
                }
                Section {
                    TextField(vendor.label, text: $label)
                } header: {
                    Text("Name, for your team")
                }
            }
            if let problem, vendor != nil {
                Section { Text(problem).foregroundStyle(WTheme.warning) }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(account == nil ? "Connect a vendor" : "Update \(account?.text("label") ?? "account")")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(action.busy) }
            ToolbarItem(placement: .confirmationAction) {
                Button(account == nil ? "Connect" : "Save") { save() }.disabled(problem != nil || action.busy)
            }
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .onAppear {
            if let account, vendorID.isEmpty {
                vendorID = account.text("vendor")
                label = account.text("label")
            }
        }
    }

    private func save() {
        guard problem == nil, let vendor else { return }
        var body: WorkspaceDocument = ["vendor": .string(vendor.id)]
        if !label.trimmedField.isEmpty { body["label"] = .string(label.trimmedField) }
        if account == nil || typed {
            var sent: WorkspaceDocument = [:]
            for (key, value) in fields where !value.trimmedField.isEmpty { sent[key] = .string(value.trimmedField) }
            body["fields"] = .object(sent)
        }
        let request = body
        let path = account.map { "agency/\(agencyID)/vendors/\($0.recordID)" } ?? "agency/\(agencyID)/vendors"
        let method: APIClient.Method = account == nil ? .post : .patch
        action.run {
            let response = try await env.api.change(method, path, request)
            fields = [:]
            saved(response.record)
            dismiss()
        }
    }
}

/// Hands the account to one client: the workspace gets a connection that reads the key through the agency.
private struct AgencyVendorProvision: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: AgencyStore
    let account: WorkspaceDocument
    @State private var clientID = ""
    @State private var confirming = false
    @State private var done: String?
    /// The client and the connection the hand-off created there, for opening its import.
    @State private var handed: (orgID: String, connectionID: String)?
    @State private var action = WorkspaceAction()

    private var used: Set<String> { Set(account.rows("clients").map { $0.text("organization_id") }) }

    var body: some View {
        Form {
            if let done {
                Section {
                    Label("Ready in \(done)", systemImage: "checkmark.circle").foregroundStyle(WTheme.positive)
                    if let handed, AppLinkParser.uuid(handed.connectionID) != nil {
                        // Opens the import in the client's workspace, asking before a switch; access is checked again there.
                        AppLinkButton(.vendorImport(connectionID: handed.connectionID, organizationID: handed.orgID),
                                      in: handed.orgID, workspaceName: done) {
                            Label("Pick mailboxes to import", systemImage: "tray.and.arrow.down")
                        }
                    }
                } footer: {
                    Text("Pick the mailboxes to bring in from \(done)’s workspace. Nothing is imported until you do.")
                }
            } else {
                Section {
                    Picker("Client", selection: $clientID) {
                        Text("Choose").tag("")
                        ForEach(store.mailboxManagedClients) { client in
                            Text(used.contains(client.id) ? "\(client.name) (already uses it)" : client.name).tag(client.id)
                        }
                    }
                } footer: {
                    Text("Only clients where you manage mailboxes are listed. No key is copied: the client’s connection reads it through the agency, and removing the account here forgets it there too.")
                }
            }
        }
        .navigationTitle("Use in a client")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if done == nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(action.busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") { confirming = true }.disabled(clientID.isEmpty || action.busy)
                }
            } else {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .confirmationDialog("Connect \(account.text("label")) in \(store.clientName(clientID))?", isPresented: $confirming,
                            titleVisibility: .visible) {
            Button("Connect") { provision() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its mailboxes become available to import in that workspace. Importing them there follows that client’s plan limits.")
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
    }

    private func provision() {
        let org = clientID, name = store.clientName(clientID)
        let path = "agency/\(store.agencyID)/vendors/\(account.recordID)/clients/\(org)"
        action.run {
            let connection = try await env.api.change(.put, path)
            handed = (org, connection.record.text("id"))
            done = name
        }
    }
}

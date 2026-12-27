import SwiftUI

/// Agency API keys (owners and admins, secret shown once); each request names its client in `Warmbly-Organization`.
struct AgencyKeysView: View {
    @Environment(AppEnvironment.self) private var env
    let agencyID: String
    @State private var role: AgencyRole?
    @State private var agencyName = ""
    @State private var issue: String?
    @State private var revision = 0
    @State private var catalog: DevPermissionCatalog?
    @State private var creating = false

    var body: some View {
        Group {
            if let role {
                if role.canManage {
                    list
                } else {
                    DevNoAccess(message: "Only the agency’s owners and admins manage its API keys.")
                }
            } else if let issue {
                ContentUnavailableView {
                    Label("Couldn’t open the agency", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(issue)
                } actions: {
                    Button("Try again") { revision += 1 }
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Agency API keys")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: revision) { await loadRole() }
    }

    private var list: some View {
        WorkspaceScreen("Agency API keys", WorkspaceQuery("agency/\(agencyID)/api-keys", query: ["limit": "100"])) {
            Section {
                Button { creating = true } label: { Label("Create API key", systemImage: "plus") }
            } footer: {
                Text("An agency key reaches any client workspace of \(agencyName.isEmpty ? "this agency" : agencyName), one per request, named in the Warmbly-Organization header. It stops working if the person who created it leaves the agency’s owners and admins.")
            }
        } content: { page, _ in
            let active = page.rows.filter { DevKeyState($0) == .active }
            let inactive = page.rows.filter { DevKeyState($0) != .active }
            Section("Active") {
                WorkspaceRows(active, empty: "No active keys.") { key in row(key) }
            }
            if !inactive.isEmpty {
                Section("Revoked and expired") {
                    ForEach(WorkspaceKeyedRow.key(inactive)) { item in row(item.row) }
                }
            }
        }
        .sheet(isPresented: $creating) {
            NavigationStack { AgencyKeyCreateView(agencyID: agencyID, catalog: $catalog) }
        }
    }

    private func row(_ key: WorkspaceDocument) -> some View {
        let state = DevKeyState(key)
        return NavigationLink {
            AgencyKeyDetailView(agencyID: agencyID, initial: key, catalog: $catalog)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(key.text("name")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                    Text(key.text("key_prefix") + "…" + key.text("key_suffix"))
                        .font(WFont.code(12)).foregroundStyle(WTheme.inkSecondary)
                    Text("Used \(key.devWhen("last_used_at", "never").lowercased())")
                        .font(.footnote).foregroundStyle(WTheme.inkTertiary)
                }
                Spacer()
                if state != .active { DevTag(text: state.title, color: state.color) }
            }
            .padding(.vertical, 2)
        }
    }

    private func loadRole() async {
        issue = nil
        do {
            let value: WorkspaceValue = try await env.api.get("agency/\(agencyID)")
            let agency = value.record.object("agency")
            guard !agency.isEmpty else { throw WorkspaceIssue("That agency does not exist or you are not part of it.") }
            agencyName = agency.text("name")
            role = AgencyRole(agency.text("role"))
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}

enum AgencyKeyCatalog {
    /// The workspace and agency bits an agency key may hold, in the shape the shared permission picker reads.
    static func load(_ api: APIClient, agencyID: String) async throws -> DevPermissionCatalog {
        let value: WorkspaceValue = try await api.get("agency/\(agencyID)/api-keys/permissions")
        let root = value.record
        let permissions = (root["workspace"]?.items ?? []) + (root["agency"]?.items ?? [])
        return DevPermissionCatalog([
            "permissions": .array(permissions),
            "presets": .object(root.object("presets")),
            "grantable": root["grantable"] ?? .null
        ])
    }
}

private struct AgencyKeyCreateView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let agencyID: String
    @Binding var catalog: DevPermissionCatalog?
    @State private var catalogIssue: String?
    @State private var name = ""
    @State private var mask: UInt64 = 0
    @State private var expiry = Expiry.never
    @State private var expiresOn = Date.now.addingTimeInterval(30 * 86_400)
    @State private var rateLimit = 60
    @State private var addresses: [String] = []
    @State private var created: WorkspaceDocument?
    @State private var stored = false
    @State private var action = WorkspaceAction()

    private enum Expiry: String, CaseIterable, Identifiable {
        case never, month, quarter, year, date
        var id: Self { self }
        var title: String {
            switch self {
            case .never: "Never"
            case .month: "In 30 days"
            case .quarter: "In 90 days"
            case .year: "In a year"
            case .date: "On a date"
            }
        }
        var days: Int? {
            switch self {
            case .month: 30
            case .quarter: 90
            case .year: 365
            default: nil
            }
        }
    }

    private var expiryDate: Date? {
        if let days = expiry.days { return Date.now.addingTimeInterval(TimeInterval(days) * 86_400) }
        guard expiry == .date else { return nil }
        return Calendar.current.date(bySettingHour: 23, minute: 59, second: 0, of: expiresOn)
    }

    private var problem: String? {
        if name.trimmedField.isEmpty { return "Name the key." }
        if name.trimmedField.count > 255 { return "Keep the name to 255 characters." }
        if mask == 0 { return "Choose at least one permission." }
        if let catalog, mask & ~catalog.grantable != 0 { return "Some chosen permissions can’t be held by an agency key." }
        if !(1...10_000).contains(rateLimit) { return "Set a rate limit from 1 to 10,000 a minute." }
        if let bad = addresses.first(where: { !DevAddress.valid($0) }) { return "\(bad) isn’t an IP address or CIDR block." }
        if addresses.count > 64 { return "Allow at most 64 addresses." }
        if let date = expiryDate, date <= .now { return "Pick an expiry in the future." }
        return nil
    }

    var body: some View {
        Form {
            if let created {
                Section {
                    DevValueRow(label: "Secret key", value: created.text("secret"), secret: true)
                } header: {
                    Text(created.text("name"))
                } footer: {
                    Text("This is the only time the full key is shown. Keep it in a password manager or your server’s secret store.")
                }
                Section { Toggle("I stored the key", isOn: $stored) }
                Section("Key") {
                    LabeledContent("Starts with", value: created.text("key_prefix"))
                    LabeledContent("Permissions", value: "\(created.devMask("permissions").nonzeroBitCount)")
                    LabeledContent("Expires", value: created.devStamp("expires_at", "Never"))
                }
            } else {
                fields
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(created == nil ? "New agency key" : "Key created")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if created == nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(action.busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { create() }.disabled(problem != nil || catalog == nil || action.busy)
                }
            } else {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(!stored) }
            }
        }
        .interactiveDismissDisabled(action.busy || (created != nil && !stored))
        .workspaceAction(action)
        .task { await loadCatalog() }
    }

    @ViewBuilder private var fields: some View {
        Section("Key") {
            TextField("Name", text: $name)
        }
        Section {
            if let catalog {
                DevAccessFields(catalog: catalog, allowed: catalog.grantable, mask: $mask)
            } else if let catalogIssue {
                Label(catalogIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                Button("Try again") { Task { await loadCatalog() } }
            } else {
                ProgressView()
            }
        } header: {
            Text("Access")
        } footer: {
            Text("Agency permissions act on the agency itself. Workspace permissions act inside whichever client a request names, and never exceed what the key’s creator can do there. An agency key can’t manage keys, members, mailbox credentials or the realtime socket.")
        }
        Section("Expiry") {
            Picker("Expires", selection: $expiry) {
                ForEach(Expiry.allCases) { Text($0.title).tag($0) }
            }
            if expiry == .date {
                DatePicker("Date", selection: $expiresOn, in: Date.now.addingTimeInterval(86_400)..., displayedComponents: .date)
            }
        }
        Section {
            APIKeyRateField(value: $rateLimit)
        } header: {
            Text("Rate limit")
        } footer: {
            Text("Requests a minute, from 1 to 10,000.")
        }
        Section {
            WorkspaceStringList(title: "Allowed IP addresses", values: $addresses)
        } header: {
            Text("Restrictions")
        } footer: {
            Text("Leave empty to allow any address. Takes an IP or a CIDR block like 10.0.0.0/8.")
        }
        if let problem, catalog != nil {
            Section { Text(problem).foregroundStyle(WTheme.warning) }
        }
    }

    private func loadCatalog() async {
        catalogIssue = nil
        if let catalog {
            if mask == 0 { mask = catalog.readOnly & catalog.grantable }
            return
        }
        do {
            let loaded = try await AgencyKeyCatalog.load(env.api, agencyID: agencyID)
            if mask == 0 { mask = loaded.readOnly & loaded.grantable }
            catalog = loaded
        } catch is CancellationError {
            return
        } catch {
            catalogIssue = error.localizedDescription
        }
    }

    private func create() {
        guard problem == nil else { return }
        var draft: WorkspaceDocument = [
            "name": .string(name.trimmedField),
            "permissions": .devMask(mask),
            "rate_limit_per_minute": .integer(rateLimit)
        ]
        if !addresses.isEmpty { draft["allowed_ips"] = .strings(addresses.map(\.trimmedField)) }
        if let date = expiryDate { draft["expires_at"] = .string(date.ISO8601Format()) }
        let fields = draft
        let path = "agency/\(agencyID)/api-keys"
        action.run {
            let response = try await env.api.change(.post, path, fields)
            guard !response.record.text("secret").isEmpty else { throw WorkspaceIssue("The server didn’t return the new key.") }
            created = response.record
        }
    }
}

private struct AgencyKeyDetailView: View {
    @Environment(AppEnvironment.self) private var env
    let agencyID: String
    @Binding var catalog: DevPermissionCatalog?
    @State private var key: WorkspaceDocument
    @State private var renaming = false
    @State private var editingIPs = false

    init(agencyID: String, initial: WorkspaceDocument, catalog: Binding<DevPermissionCatalog?>) {
        self.agencyID = agencyID
        _catalog = catalog
        _key = State(initialValue: initial)
    }

    private var path: String { "agency/\(agencyID)/api-keys/\(key.recordID)" }
    private var state: DevKeyState { DevKeyState(key) }

    var body: some View {
        List {
            Section {
                LabeledContent("Name", value: key.text("name"))
                LabeledContent("Key") {
                    Text(key.text("key_prefix") + "…" + key.text("key_suffix")).font(WFont.code(13)).textSelection(.enabled)
                }
                LabeledContent("Status") { DevTag(text: state.title, color: state.color) }
                LabeledContent("Created", value: key.devStamp("created_at"))
                LabeledContent("Expires", value: key.devStamp("expires_at", "Never"))
                if state == .revoked {
                    LabeledContent("Revoked", value: key.devStamp("revoked_at", "Yes"))
                    if !key.text("revoked_reason").isEmpty { Text(key.text("revoked_reason")).font(.footnote).foregroundStyle(WTheme.inkSecondary) }
                }
            }
            Section("Use") {
                LabeledContent("Last used", value: key.devWhen("last_used_at"))
                if !key.text("last_request_ip").isEmpty {
                    LabeledContent("Last address") { Text(key.text("last_request_ip")).font(WFont.code(13)).textSelection(.enabled) }
                }
                LabeledContent("Rate limit", value: "\(key.int("rate_limit_per_minute").formatted()) a minute")
            }
            Section {
                NavigationLink {
                    DevGrantedList(title: "Permissions", mask: key.devMask("permissions"), catalog: catalog)
                } label: {
                    LabeledContent("Permissions", value: "\(key.devMask("permissions").nonzeroBitCount)")
                }
                let ips = key.strings("allowed_ips")
                LabeledContent("Allowed addresses", value: ips.isEmpty ? "Any" : ips.joined(separator: ", "))
            } header: {
                Text("Access")
            } footer: {
                Text("Permissions are fixed when a key is created. Create a new key to change them.")
            }
            if state != .revoked {
                Section {
                    Button { renaming = true } label: { Label("Rename", systemImage: "pencil") }
                    Button { editingIPs = true } label: { Label("Edit allowed addresses", systemImage: "network") }
                    AgencyActionButton(title: "Revoke key", symbol: "xmark.octagon", destructive: true,
                                       confirmation: "Revoke \(key.text("name"))?",
                                       message: "Anything using this key stops working at once. This can’t be undone.") {
                        try await env.api.change(.delete, path)
                        key["status"] = .string("revoked")
                        key["revoked_at"] = .string(Date.now.ISO8601Format())
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(key.text("name", "API key"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if catalog == nil { catalog = try? await AgencyKeyCatalog.load(env.api, agencyID: agencyID) }
        }
        .sheet(isPresented: $renaming) {
            NavigationStack {
                AgencyKeyPatchForm(title: "Rename key", path: path, initialName: key.text("name"), initialIPs: nil) { key = $0 }
            }
        }
        .sheet(isPresented: $editingIPs) {
            NavigationStack {
                AgencyKeyPatchForm(title: "Allowed addresses", path: path, initialName: nil, initialIPs: key.strings("allowed_ips")) { key = $0 }
            }
        }
    }
}

/// Renames a key or replaces its IP allowlist; an empty list allows any address.
private struct AgencyKeyPatchForm: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let title: String
    let path: String
    let initialName: String?
    let initialIPs: [String]?
    let saved: (WorkspaceDocument) -> Void
    @State private var name = ""
    @State private var ips: [String] = []
    @State private var seeded = false
    @State private var action = WorkspaceAction()

    private var problem: String? {
        if initialName != nil {
            if name.trimmedField.isEmpty { return "Name the key." }
            if name.trimmedField.count > 255 { return "Keep the name to 255 characters." }
            if name.trimmedField == initialName { return "" }
        }
        if let initialIPs {
            if let bad = ips.first(where: { !DevAddress.valid($0) }) { return "\(bad) isn’t an IP address or CIDR block." }
            if ips.count > 64 { return "Allow at most 64 addresses." }
            if ips == initialIPs { return "" }
        }
        return nil
    }

    var body: some View {
        Form {
            if initialName != nil {
                Section { TextField("Name", text: $name) }
            }
            if initialIPs != nil {
                Section {
                    WorkspaceStringList(title: "Allowed IP addresses", values: $ips)
                } footer: {
                    Text("Leave empty to allow any address. Takes an IP or a CIDR block like 10.0.0.0/8.")
                }
            }
            if let problem, !problem.isEmpty {
                Section { Text(problem).foregroundStyle(WTheme.warning) }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(action.busy) }
            ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(problem != nil || action.busy) }
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .onAppear {
            guard !seeded else { return }
            seeded = true
            name = initialName ?? ""
            ips = initialIPs ?? []
        }
    }

    private func save() {
        guard problem == nil else { return }
        var body: WorkspaceDocument = [:]
        if initialName != nil { body["name"] = .string(name.trimmedField) }
        // An empty array, not an absent field, clears the allowlist.
        if initialIPs != nil { body["allowed_ips"] = .strings(ips.map(\.trimmedField)) }
        let request = body, target = path
        action.run {
            let response = try await env.api.change(.patch, target, request)
            saved(response.record)
            dismiss()
        }
    }
}

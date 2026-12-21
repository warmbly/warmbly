import SwiftUI

/// What each connected CRM calls things and which contact fields it lets anyone clear.
struct CRMProviderTerms: Equatable {
    let id: String

    var name: String { CRMProviderName.label(id) }
    var pipedrive: Bool { id == "pipedrive" }
    var person: String { pipedrive ? "person" : "contact" }
    var company: String { pipedrive ? "Organization" : "Company" }
    var lifecycle: String { pipedrive ? "Label" : "Lifecycle stage" }
    var lifecycles: String { pipedrive ? "Labels" : "Lifecycle stages" }
    var owners: String { pipedrive ? "users" : "owners" }
    var properties: String { pipedrive ? "fields" : "properties" }
    var taskTypes: String { pipedrive ? "Activity types" : "Task types" }
    var hasLeadStatus: Bool { id == "hubspot" }
    // Pipedrive refuses a person without an owner.
    var clearsOwner: Bool { id == "hubspot" }
    var optedOut: String { pipedrive ? "Unsubscribed from email in Pipedrive." : "Opted out of email in HubSpot." }

    /// A record link from the provider: HTTPS on the provider's own domain, without credentials, query or fragment.
    func recordURL(_ raw: String) -> URL? {
        let domain = pipedrive ? "pipedrive.com" : "hubspot.com"
        guard var parts = URLComponents(string: raw.trimmingCharacters(in: .whitespaces)),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              let host = parts.host?.lowercased(), host == domain || host.hasSuffix("." + domain) else { return nil }
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}

/// The provider and connection a contact screen was read under; an action never lands on another.
private struct CRMConnection: Equatable {
    let provider: String
    let connectionID: String

    init(_ settings: WorkspaceDocument) {
        provider = settings.text("provider", "native")
        connectionID = settings.text("connection_id")
    }

    var external: Bool { CRMProviderName.isExternal(provider) }

    /// Reads the settings again and refuses when the workspace has switched provider or connection.
    func verify(_ api: APIClient) async throws {
        let current: WorkspaceDocument = try await api.get("crm/settings")
        guard CRMConnection(current) == self else {
            throw WorkspaceIssue("The workspace\u{2019}s CRM connection changed, so nothing was done. Go back and open this contact again.")
        }
    }
}

private enum CRMContactValue {
    static func owner(_ view: WorkspaceDocument) -> String { view.object("owner").text("external_id") }
    static func lifecycle(_ view: WorkspaceDocument) -> String { view.object("lifecycle_stage").text("value") }
    static func lead(_ view: WorkspaceDocument) -> String { view.object("lead_status").text("value") }

    static func ownerName(_ owner: WorkspaceDocument) -> String {
        let name = (owner.text("first_name") + " " + owner.text("last_name")).trimmedField
        return name.isEmpty ? owner.text("email") : name
    }

    static func date(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    /// The sentence for a failed CRM read or write; a refusal of access is never shown as a passing fault.
    static func message(_ error: Error, _ terms: CRMProviderTerms?) -> String {
        guard let failure = error as? APIError else { return error.localizedDescription }
        let name = terms?.name ?? "your CRM"
        switch failure.code {
        case "crm_reauth_required": return "Reconnect \(name) in Integrations to keep this contact in sync."
        case "crm_unavailable": return "\(name) did not answer. Try again in a moment."
        case "crm_contact_missing":
            return failure.errorDescription ?? "\(name) has no \(terms?.person ?? "contact") with this email address."
        default: break
        }
        if case .server(403, _) = failure { return "You don\u{2019}t have access to this contact\u{2019}s CRM details." }
        return failure.localizedDescription
    }

    static func denied(_ error: Error) -> Bool {
        if let scope = error as? RequestScopeError { return scope != .workspaceSwitching }
        guard let failure = error as? APIError else { return false }
        switch failure {
        case .server(let status, _): return status == 403 || status == 404
        case .unauthorized: return true
        default: return false
        }
    }
}

/// The connected CRM's side of one contact, read for one member, workspace and provider connection.
@MainActor @Observable
private final class CRMContactModel {
    private(set) var owner: WorkspaceOwner?
    private(set) var connection: CRMConnection?
    private(set) var settings: WorkspaceDocument = [:]
    private(set) var contact: WorkspaceDocument?
    private(set) var loading = false
    private(set) var issue: String?
    /// The last read was refused outright, so nothing earlier stays on screen.
    private(set) var denied = false
    private(set) var refreshing = false
    private(set) var refreshIssue: String?
    private var generation = 0

    var loaded: Bool { connection != nil }
    var terms: CRMProviderTerms? { connection.flatMap { $0.external ? CRMProviderTerms(id: $0.provider) : nil } }

    func load(_ api: APIClient, id: String, owner: WorkspaceOwner?, refresh: Bool) async {
        if owner != self.owner { clear() }
        self.owner = owner
        generation += 1
        let request = generation
        loading = true
        defer { if request == generation { loading = false } }
        do {
            let settings: WorkspaceDocument = try await WorkspaceContext.$owner.withValue(owner) { try await api.get("crm/settings") }
            guard request == generation else { return }
            let next = CRMConnection(settings)
            if next != connection { contact = nil; refreshIssue = nil }
            self.settings = settings
            connection = next
            denied = false
            guard next.external else {
                issue = nil
                return
            }
            let view: WorkspaceDocument = try await WorkspaceContext.$owner.withValue(owner) { try await api.get("crm/contacts/\(id)") }
            guard request == generation else { return }
            contact = view
            issue = nil
        } catch {
            guard request == generation, !(error is CancellationError) else { return }
            if CRMContactValue.denied(error) {
                clear()
                denied = true
            }
            issue = CRMContactValue.message(error, terms)
            return
        }
        if refresh { await self.refresh(api, id: id) }
    }

    /// Asks the provider for the record now; what is on screen stays if it cannot answer.
    func refresh(_ api: APIClient, id: String) async {
        guard let connection, connection.external, !refreshing else { return }
        let request = generation, owner = owner
        refreshing = true
        defer { refreshing = false }
        do {
            let view = try await WorkspaceContext.$owner.withValue(owner) { try await api.change(.post, "crm/contacts/\(id)/refresh") }
            guard request == generation, self.connection == connection else { return }
            contact = view.record
            refreshIssue = nil
        } catch {
            guard request == generation, !(error is CancellationError) else { return }
            refreshIssue = CRMContactValue.message(error, terms)
        }
    }

    /// A write's answer, taken only for the member, workspace and connection it was made under.
    func accept(_ view: WorkspaceDocument, owner: WorkspaceOwner?, connection: CRMConnection) {
        guard owner == self.owner, connection == self.connection else { return }
        contact = view
        refreshIssue = nil
    }

    func clear() {
        generation += 1
        connection = nil
        settings = [:]
        contact = nil
        issue = nil
        denied = false
        refreshIssue = nil
        loading = false
    }
}

struct CRMContactView: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    @State private var model = CRMContactModel()

    var body: some View {
        let owner = env.session.workspaceOwner
        List {
            if let issue = model.issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    if !model.denied {
                        if model.contact != nil {
                            Text("Showing what was last loaded.").font(.footnote).foregroundStyle(.secondary)
                        }
                        Button("Try again") { reload(owner) }.disabled(model.loading)
                    }
                }
            }
            if model.owner == owner, let connection = model.connection {
                if let terms = model.terms {
                    external(terms, connection: connection, owner: owner)
                } else {
                    Section {
                        WorkspaceRow("Runs on Warmbly\u{2019}s own CRM", "Owner, deals and tasks for this contact live in Warmbly.",
                                     symbol: "person.crop.circle.badge.checkmark")
                    } footer: {
                        Text("Connect HubSpot or Pipedrive and choose it as the workspace CRM to see its side of this contact here.")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if !model.loaded && model.issue == nil { ProgressView() } }
        .navigationTitle("Connected CRM")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: owner) { await model.load(env.api, id: id, owner: owner, refresh: true) }
        .refreshable { await model.load(env.api, id: id, owner: env.session.workspaceOwner, refresh: true) }
        .crmWorkspaceBound()
    }

    private func reload(_ owner: WorkspaceOwner?) {
        Task { await model.load(env.api, id: id, owner: owner, refresh: false) }
    }

    @ViewBuilder
    private func external(_ terms: CRMProviderTerms, connection: CRMConnection, owner: WorkspaceOwner?) -> some View {
        let account = model.settings.object("account")
        let scopes = account.strings("missing_scopes")
        let disconnected = ["reauth_required", "disconnected"].contains(account.text("status"))
        let editable = env.session.canAct(.manageContacts)
        Section {
            WorkspaceRow("\(terms.name) \(terms.person)", account.text("name"),
                         symbol: disconnected || !scopes.isEmpty ? "exclamationmark.triangle.fill" : "link",
                         color: disconnected || !scopes.isEmpty ? WTheme.warning : WTheme.accentDeep)
            if disconnected || !scopes.isEmpty {
                Label(disconnected ? "The \(terms.name) connection needs attention. Reconnect it to keep this \(terms.person) in sync."
                                   : "The \(terms.name) connection is missing permissions: \(scopes.joined(separator: ", ")).",
                      systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.warning)
                if env.session.canAct(.manageSettings) || env.session.can(.useIntegrations) {
                    NavigationLink("Reconnect in Integrations") { IntegrationsView() }
                }
            }
            if model.refreshing {
                Label("Checking \(terms.name)\u{2026}", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.secondary)
            } else if let issue = model.refreshIssue {
                Label("Couldn\u{2019}t refresh from \(terms.name): \(issue)", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
            Button("Refresh from \(terms.name)", systemImage: "arrow.clockwise") {
                Task { await model.refresh(env.api, id: id) }
            }
            .disabled(model.refreshing || model.contact == nil)
        }
        if let contact = model.contact {
            if contact.flag("linked") {
                linked(contact, terms: terms, connection: connection, owner: owner, editable: editable && !disconnected)
            } else {
                unlinked(terms, connection: connection, owner: owner, editable: editable && !disconnected)
            }
        }
    }

    @ViewBuilder
    private func unlinked(_ terms: CRMProviderTerms, connection: CRMConnection, owner: WorkspaceOwner?, editable: Bool) -> some View {
        let creates = model.settings.object("config").flag("create_contacts")
        Section {
            WorkspaceRow("Not in \(terms.name) yet", "No \(terms.name) \(terms.person) matches this contact\u{2019}s email address.",
                         symbol: "person.crop.circle.badge.questionmark", color: WTheme.inkSecondary)
            if editable {
                let prompt = creates
                    ? "Look for this email address in \(terms.name) and create a \(terms.person) there when none matches?"
                    : "Look for this email address in \(terms.name) and link the \(terms.person) it finds? Nothing is created."
                WorkspaceButton(creates ? "Find or add in \(terms.name)" : "Find in \(terms.name)", symbol: "link.badge.plus",
                                confirmation: prompt) {
                    try await connection.verify(env.api)
                    let view = try await env.api.change(.post, "crm/contacts/\(id)/link")
                    model.accept(view.record, owner: owner, connection: connection)
                }
            }
        } footer: {
            if !editable {
                Text("Someone who can manage contacts can link this contact to \(terms.name).")
            } else if creates {
                Text("\(terms.name) settings allow Warmbly to create a \(terms.person) when no match exists.")
            }
        }
    }

    @ViewBuilder
    private func linked(_ contact: WorkspaceDocument, terms: CRMProviderTerms, connection: CRMConnection,
                        owner: WorkspaceOwner?, editable: Bool) -> some View {
        if contact.flag("opted_out") {
            Section {
                Label(terms.optedOut, systemImage: "nosign").foregroundStyle(WTheme.negative)
            }
        }
        Section {
            let person = contact.object("owner")
            let ownerName = CRMContactValue.ownerName(person)
            LabeledContent("Owner") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(person.isEmpty ? "No owner" : ownerName.isEmpty ? "A \(terms.name) user Warmbly hasn\u{2019}t synced" : ownerName)
                    if !ownerName.isEmpty, !person.text("email").isEmpty, person.text("email") != ownerName {
                        Text(person.text("email")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.trailing)
            }
            option(terms.lifecycle, contact.object("lifecycle_stage"))
            if terms.hasLeadStatus { option("Lead status", contact.object("lead_status")) }
            let company = contact.object("company")
            if !company.isEmpty {
                let title = company.text("name", company.text("domain"))
                if let url = terms.recordURL(company.text("url")) {
                    Link(destination: url) {
                        LabeledContent(terms.company) {
                            Label(title.isEmpty ? "Open in \(terms.name)" : title, systemImage: "arrow.up.right.square")
                        }
                    }
                } else {
                    LabeledContent(terms.company, value: title)
                }
                if !company.text("domain").isEmpty && company.text("domain") != title {
                    LabeledContent("Domain", value: company.text("domain"))
                }
            }
            if let url = terms.recordURL(contact.text("url")) {
                Link(destination: url) { Label("Open in \(terms.name)", systemImage: "arrow.up.right.square") }
            }
            if editable {
                NavigationLink {
                    CRMContactEditor(id: id, terms: terms, connection: connection, baseline: contact) { view in
                        model.accept(view, owner: owner, connection: connection)
                    }
                } label: {
                    Label("Edit in \(terms.name)", systemImage: "pencil")
                }
            }
        } header: {
            Text("In \(terms.name)")
        } footer: {
            if let synced = CRMContactValue.date(contact.text("synced_at")) {
                Text("Last synced \(synced.formatted(.relative(presentation: .named))).")
            } else if !editable {
                Text("Read only. Someone who can manage contacts can edit these.")
            }
        }
        Section(terms.properties.capitalized) {
            let properties = contact.rows("properties")
            if properties.isEmpty {
                Text("No \(terms.name) \(terms.properties) are chosen for display. Pick them in the CRM provider sync settings.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(properties.indices, id: \.self) { index in
                    let property = properties[index]
                    let value = property.text("value")
                    LabeledContent(property.text("label", property.text("name"))) {
                        Text(value.isEmpty ? "Not set" : value)
                            .foregroundStyle(value.isEmpty ? .secondary : .primary)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func option(_ title: String, _ value: WorkspaceDocument) -> some View {
        LabeledContent(title, value: value.isEmpty ? "Not set" : value.text("label", value.text("value")))
    }
}

/// Owner, lifecycle (a label in Pipedrive) and lead status, written to the provider. Only the fields changed here are sent.
private struct CRMContactEditor: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    let terms: CRMProviderTerms
    let connection: CRMConnection
    let baseline: WorkspaceDocument
    let saved: (WorkspaceDocument) -> Void
    @State private var owner: String
    @State private var lifecycle: String
    @State private var lead: String
    @State private var metadata: WorkspaceDocument?
    @State private var metadataIssue: String?
    @State private var owners: [WorkspaceDocument]?
    @State private var ownersIssue: String?

    init(id: String, terms: CRMProviderTerms, connection: CRMConnection, baseline: WorkspaceDocument,
         saved: @escaping (WorkspaceDocument) -> Void) {
        self.id = id
        self.terms = terms
        self.connection = connection
        self.baseline = baseline
        self.saved = saved
        _owner = State(initialValue: CRMContactValue.owner(baseline))
        _lifecycle = State(initialValue: CRMContactValue.lifecycle(baseline))
        _lead = State(initialValue: CRMContactValue.lead(baseline))
    }

    private struct Change {
        let key: String
        let label: String
        let value: String
        let original: (WorkspaceDocument) -> String
    }

    private var changes: [Change] {
        var out: [Change] = []
        if owner != CRMContactValue.owner(baseline) {
            out.append(Change(key: "owner_external_id", label: "owner", value: owner, original: CRMContactValue.owner))
        }
        if lifecycle != CRMContactValue.lifecycle(baseline) {
            out.append(Change(key: "lifecycle_stage", label: terms.lifecycle.lowercased(), value: lifecycle, original: CRMContactValue.lifecycle))
        }
        if terms.hasLeadStatus, lead != CRMContactValue.lead(baseline) {
            out.append(Change(key: "lead_status", label: "lead status", value: lead, original: CRMContactValue.lead))
        }
        return out
    }

    var body: some View {
        let pending = changes
        let summary = pending.map(\.label).joined(separator: ", ")
        let clearsRefused = pending.contains { $0.key == "owner_external_id" && $0.value.isEmpty } && !terms.clearsOwner
        WorkspaceEditor("Edit in \(terms.name)", valid: !pending.isEmpty && !clearsRefused,
                        confirmation: "Update the \(summary) of this \(terms.person) in \(terms.name)?") {
            try await save(pending)
        } content: {
            Section {
                ownerField
            } footer: {
                if !terms.clearsOwner { Text("Every Pipedrive person has an owner, so it can be changed but not removed.") }
            }
            Section {
                choice(terms.lifecycle, selection: $lifecycle, source: "lifecycle_stages", current: baseline.object("lifecycle_stage"),
                       clears: true)
                if terms.hasLeadStatus {
                    choice("Lead status", selection: $lead, source: "lead_statuses", current: baseline.object("lead_status"), clears: true)
                }
            } footer: {
                if terms.pipedrive { Text("Changing the label replaces the one shown here and keeps the person\u{2019}s other labels.") }
            }
        }
        .task(id: env.session.workspaceOwner) { await loadChoices() }
        .crmWorkspaceBound()
    }

    @ViewBuilder private var ownerField: some View {
        if let owners {
            NavigationLink {
                CRMOwnerPicker(terms: terms, owners: owners, current: baseline.object("owner"), selection: $owner)
            } label: {
                LabeledContent("Owner", value: ownerLabel(owners))
            }
        } else if let ownersIssue {
            unavailable("Owner", value: ownerLabel([]), issue: ownersIssue)
        } else {
            LabeledContent("Owner") { ProgressView() }
        }
    }

    private func ownerLabel(_ owners: [WorkspaceDocument]) -> String {
        if owner.isEmpty { return "No owner" }
        if let row = owners.first(where: { $0.text("external_id") == owner }) {
            let name = CRMContactValue.ownerName(row)
            if !name.isEmpty { return name }
        }
        let current = baseline.object("owner")
        if current.text("external_id") == owner, !CRMContactValue.ownerName(current).isEmpty { return CRMContactValue.ownerName(current) }
        return "A \(terms.name) user Warmbly hasn\u{2019}t synced"
    }

    @ViewBuilder
    private func choice(_ title: String, selection: Binding<String>, source: String, current: WorkspaceDocument, clears: Bool) -> some View {
        if let metadata {
            let listed = metadata.rows(source).map { ($0.text("value"), $0.text("label", $0.text("value"))) }
            let unlisted = !current.text("value").isEmpty && !listed.contains { $0.0 == current.text("value") }
            Picker(title, selection: selection) {
                if clears || selection.wrappedValue.isEmpty { Text("Not set").tag("") }
                if unlisted { Text(current.text("label", current.text("value"))).tag(current.text("value")) }
                ForEach(listed, id: \.0) { value, label in Text(label).tag(value) }
            }
            .pickerStyle(.navigationLink)
        } else if let metadataIssue {
            unavailable(title, value: current.isEmpty ? "Not set" : current.text("label", current.text("value")), issue: metadataIssue)
        } else {
            LabeledContent(title) { ProgressView() }
        }
    }

    private func unavailable(_ title: String, value: String, issue: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(title, value: value)
            Label("Couldn\u{2019}t load the choices from \(terms.name): \(issue)", systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(WTheme.warning)
            Button("Try again") { Task { await loadChoices() } }.buttonStyle(.borderless)
        }
    }

    private func loadChoices() async {
        let scope = env.session.workspaceOwner, api = env.api
        metadataIssue = nil
        ownersIssue = nil
        do {
            let meta: WorkspaceDocument = try await WorkspaceContext.$owner.withValue(scope) { try await api.get("crm/metadata") }
            guard scope == env.session.workspaceOwner else { return }
            metadata = meta
        } catch {
            if !(error is CancellationError) { metadataIssue = CRMContactValue.message(error, terms) }
        }
        do {
            let list: WorkspaceValue = try await WorkspaceContext.$owner.withValue(scope) { try await api.get("crm/owners") }
            guard scope == env.session.workspaceOwner else { return }
            owners = list.record.rows("data")
        } catch {
            if !(error is CancellationError) { ownersIssue = CRMContactValue.message(error, terms) }
        }
    }

    private func save(_ pending: [Change]) async throws {
        guard !pending.isEmpty else { return }
        try await connection.verify(env.api)
        let latest: WorkspaceDocument = try await env.api.get("crm/contacts/\(id)")
        guard latest.flag("linked") else {
            throw WorkspaceIssue("This contact is no longer linked to \(terms.name), so nothing was changed.")
        }
        let moved = pending.filter { $0.original(latest) != $0.original(baseline) && $0.original(latest) != $0.value }
        guard moved.isEmpty else {
            saved(latest)
            throw WorkspaceIssue("The \(moved.map(\.label).joined(separator: ", ")) changed in \(terms.name) since you opened this, so nothing was saved. Go back to see the newer values.")
        }
        var body: WorkspaceDocument = [:]
        for change in pending { body[change.key] = .string(change.value) }
        let view = try await env.api.change(.patch, "crm/contacts/\(id)", body)
        saved(view.record)
    }
}

/// Provider owners by name and email; archived ones are offered only when already chosen.
private struct CRMOwnerPicker: View {
    let terms: CRMProviderTerms
    let owners: [WorkspaceDocument]
    let current: WorkspaceDocument
    @Binding var selection: String
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    private var shown: [WorkspaceDocument] {
        let needle = search.trimmedField.lowercased()
        return owners
            .filter { !$0.flag("archived") || $0.text("external_id") == current.text("external_id") || $0.text("external_id") == selection }
            .filter { needle.isEmpty || CRMContactValue.ownerName($0).lowercased().contains(needle) || $0.text("email").lowercased().contains(needle) }
            .sorted { CRMContactValue.ownerName($0).localizedStandardCompare(CRMContactValue.ownerName($1)) == .orderedAscending }
    }

    var body: some View {
        List {
            if terms.clearsOwner && search.isEmpty { row("No owner", "", id: "") }
            let unsynced = current.text("external_id")
            if !unsynced.isEmpty, !owners.contains(where: { $0.text("external_id") == unsynced }), search.isEmpty {
                row(CRMContactValue.ownerName(current).isEmpty ? "Current owner (not synced to Warmbly)" : CRMContactValue.ownerName(current),
                    current.text("email"), id: unsynced)
            }
            ForEach(shown.indices, id: \.self) { index in
                let owner = shown[index]
                let name = CRMContactValue.ownerName(owner)
                row(name.isEmpty ? "Unnamed \(terms.name) user" : name, owner.text("email") == name ? "" : owner.text("email"),
                    id: owner.text("external_id"), archived: owner.flag("archived"))
            }
            if shown.isEmpty && !search.isEmpty { Text("No \(terms.owners) match.").foregroundStyle(.secondary) }
            if owners.isEmpty { Text("\(terms.name) listed no \(terms.owners).").foregroundStyle(.secondary) }
        }
        .searchable(text: $search, prompt: "Search \(terms.owners)")
        .navigationTitle("Owner")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ title: String, _ subtitle: String, id: String, archived: Bool = false) -> some View {
        Button {
            selection = id
            dismiss()
        } label: {
            HStack {
                WorkspaceRow(title, archived ? [subtitle, "Deactivated"].filter { !$0.isEmpty }.joined(separator: " · ") : subtitle)
                if selection == id {
                    Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep).accessibilityLabel("Selected")
                }
            }
        }
        .frame(minHeight: 44)
    }
}

/// The provider's vocabulary from `GET /crm/metadata`: contact fields, lifecycle stages, lead statuses, task types and pipelines.
struct CRMProviderFieldsView: View {
    @Environment(AppEnvironment.self) private var env
    let provider: String
    @State private var search = ""

    private var terms: CRMProviderTerms { CRMProviderTerms(id: provider) }

    var body: some View {
        Group {
            if env.session.can(.viewContacts) {
                WorkspaceScreen("\(terms.name) \(terms.properties)", .init("crm/metadata")) { page, _ in
                    directory(page.root)
                }
                .searchable(text: $search, prompt: "Search names, types and groups")
            } else {
                ContentUnavailableView("No access", systemImage: "lock",
                                       description: Text("Your role can\u{2019}t view CRM fields in this workspace."))
            }
        }
        .crmWorkspaceBound()
    }

    private func matches(_ parts: String...) -> Bool {
        let needle = search.trimmedField.lowercased()
        return needle.isEmpty || parts.contains { $0.lowercased().contains(needle) }
    }

    @ViewBuilder private func directory(_ metadata: WorkspaceDocument) -> some View {
        let lists: [(String, String)] = [
            ("lifecycle_stages", terms.lifecycles), ("lead_statuses", "Lead statuses"),
            ("task_types", terms.taskTypes), ("pipelines", "Deal pipelines")
        ]
        let properties = metadata.rows("properties").filter {
            matches($0.text("label"), $0.text("name"), $0.text("group_name"), $0.text("type"))
        }
        if metadata.rows("properties").isEmpty && lists.allSatisfy({ metadata.rows($0.0).isEmpty }) {
            Text("\(terms.name) returned no fields or options for this connection.").foregroundStyle(.secondary)
        } else {
            let groups = Dictionary(grouping: properties) { $0.text("group_name", "Other") }
            ForEach(groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { group in
                Section(group) {
                    let rows = groups[group] ?? []
                    ForEach(rows.indices, id: \.self) { index in field(rows[index]) }
                }
            }
            if properties.isEmpty && !search.isEmpty {
                Text("No \(terms.properties) match.").foregroundStyle(.secondary)
            }
            ForEach(lists, id: \.0) { key, title in
                let options = metadata.rows(key).filter { matches($0.text("label"), $0.text("value"), title) }
                if !options.isEmpty {
                    Section(title) {
                        ForEach(options.indices, id: \.self) { index in
                            let option = options[index]
                            LabeledContent(option.text("label", option.text("value"))) {
                                Text(option.text("value")).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
    }

    private func field(_ row: WorkspaceDocument) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.text("label", row.text("name"))).font(.body.weight(.medium))
                Spacer()
                if row.flag("read_only") {
                    Text("Read only").font(.caption.weight(.medium)).foregroundStyle(WTheme.warning)
                }
            }
            HStack(spacing: 8) {
                Text(row.text("name")).font(.footnote.monospaced()).textSelection(.enabled)
                if !row.text("type").isEmpty { Text(row.text("type").workspaceLabel).font(.footnote) }
            }
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

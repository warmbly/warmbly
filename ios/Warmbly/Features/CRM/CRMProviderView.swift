import SwiftUI

struct CRMProviderView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        WorkspaceScreen("CRM provider", .init("crm/settings")) { page, load in
            let settings = page.root
            let external = ["hubspot", "pipedrive"].contains(settings.text("provider"))
            let manage = env.session.canAct(.manageSettings)
            Section {
                let account = settings.object("account")
                let name = CRMProviderName.label(settings.text("provider", "native"))
                let scopes = account.strings("missing_scopes")
                let reconnect = external && (!scopes.isEmpty || ["reauth_required", "disconnected"].contains(account.text("status")))
                WorkspaceRow(external ? "Runs on \(name)" : "Runs on Warmbly\u{2019}s own CRM", account.text("name"),
                             symbol: reconnect ? "exclamationmark.triangle.fill" : "link",
                             color: reconnect ? WTheme.warning : WTheme.accentDeep)
                if external {
                    if !account.text("status").isEmpty { LabeledContent("Connection", value: account.text("status").workspaceLabel) }
                    if !account.text("health").isEmpty { LabeledContent("Health", value: account.text("health").workspaceLabel) }
                    if !scopes.isEmpty {
                        Text("The connection is missing permissions \(name) mode needs: \(scopes.joined(separator: ", ")).")
                            .font(.footnote).foregroundStyle(WTheme.warning)
                    }
                    if reconnect && (manage || env.session.can(.useIntegrations)) {
                        NavigationLink("Reconnect in Integrations") { IntegrationsView() }
                    }
                    if let url = CRMMeeting.webURL(account.text("app_url")) {
                        Link(destination: url) { Label("Open \(name)", systemImage: "arrow.up.right.square") }
                    }
                }
                if manage {
                    NavigationLink("Change provider") { CRMProviderChoice(settings: settings, saved: load.reload) }
                }
            }
            if external {
                Section("Synchronization") {
                    NavigationLink("Health and failures") { CRMSyncView(provider: settings.text("provider")) }
                    NavigationLink("Owner mapping") { CRMOwnersView() }
                    NavigationLink("Provider fields") { CRMProviderFieldsView(provider: settings.text("provider")) }
                    if manage {
                        NavigationLink("Configure sync and enrollment") { CRMSyncEditor(settings: settings, saved: load.reload) }
                        NavigationLink("Copy existing CRM records") { CRMBackfill() }
                    }
                    if env.session.canAct(.manageContacts) {
                        NavigationLink("Import a list") { CRMListsView() }
                    }
                }
            }
        }
    }
}

private struct CRMProviderChoice: View {
    @Environment(AppEnvironment.self) private var env
    let settings: WorkspaceDocument
    let saved: () -> Void
    @State private var provider = ""
    @State private var connection: [String] = []

    var body: some View {
        WorkspaceScreen("Change provider", .init("integrations/connections", key: "connections")) { page, _ in
            let options = page.rows.filter { $0.text("provider") == provider }
            Section {
                Picker("CRM", selection: $provider) {
                    Text("Choose").tag("")
                    Text("Warmbly").tag("native")
                    Text("HubSpot").tag("hubspot")
                    Text("Pipedrive").tag("pipedrive")
                }
                .onChange(of: provider) { connection = [] }
                if provider != "native" && !provider.isEmpty {
                    WorkspaceRows(options, empty: "Connect this provider under Integrations first.") { row in
                        Button { connection = [row.recordID] } label: {
                            WorkspaceRow(row.text("external_account_name", row.displayTitle), row.text("status"),
                                         symbol: connection.contains(row.recordID) ? "checkmark.circle.fill" : "circle")
                        }
                    }
                    if options.isEmpty {
                        NavigationLink("Connect \(CRMProviderName.label(provider)) in Integrations") { IntegrationsView() }
                    }
                }
            } footer: {
                Text("Changing provider switches which pipelines, deals and tasks appear in your workspace. Review sync and enrollment settings after switching.")
            }
            WorkspaceButton("Switch provider", confirmation: "Switch from \(CRMProviderName.label(settings.text("provider", "native"))) to \(CRMProviderName.label(provider)) for everyone in this workspace?") {
                var fields: WorkspaceDocument = ["provider": .string(provider)]
                if let id = connection.first { fields["connection_id"] = .string(id) }
                try await env.api.change(.put, "crm/settings", fields)
                saved()
                dismiss()
            }
            .disabled(provider.isEmpty || (provider != "native" && connection.isEmpty) || unchanged)
        }
        .crmWorkspaceBound()
    }

    /// Choosing what the workspace already runs on would change nothing.
    private var unchanged: Bool {
        provider == settings.text("provider", "native") && (provider == "native" || connection.first == settings.text("connection_id"))
    }

    @Environment(\.dismiss) private var dismiss
}

private struct CRMSyncEditor: View {
    @Environment(AppEnvironment.self) private var env
    let settings: WorkspaceDocument
    let saved: () -> Void
    @State private var config: WorkspaceDocument
    @State private var mapping: [WorkspaceDocument]
    /// Nil until the provider's vocabulary loads; provider-named fields stay read-only without it.
    @State private var loadedMetadata: WorkspaceDocument?
    @State private var metadataIssue: String?
    @State private var customKeys: [String] = []
    @State private var complete = false
    /// Mappings this screen does not edit (email, the match key) go back exactly as they came.
    private let kept: [String]

    init(settings: WorkspaceDocument, saved: @escaping () -> Void) {
        self.settings = settings
        self.saved = saved
        let config = settings.object("config")
        _config = State(initialValue: config)
        let fields = config.object("field_map")
        let directions = config.object("field_direction")
        kept = fields.keys.filter { $0 == "email" }
        _mapping = State(initialValue: fields.keys.sorted().filter { $0 != "email" }.map {
            ["key": .string($0), "value": fields[$0] ?? .string(""), "direction": .string(directions.text($0, "both"))]
        })
    }

    private var tooManyDisplayed: Bool { config.strings("display_properties").count > 40 }
    private var metadata: WorkspaceDocument { loadedMetadata ?? [:] }
    private var terms: CRMProviderTerms { CRMProviderTerms(id: settings.text("provider")) }

    /// Warmbly fields mapped more than once; saving would keep only one of them.
    private var duplicateKeys: [String] {
        let keys = mapping.map { $0.text("key").trimmedField }.filter { !$0.isEmpty }
        return Array(Set(keys.filter { key in keys.filter { $0 == key }.count > 1 })).sorted()
    }

    var body: some View {
        WorkspaceEditor("Sync settings", valid: !tooManyDisplayed && duplicateKeys.isEmpty,
                        confirmation: "Apply these CRM sync and enrollment rules to the workspace?", save: save) {
            if loadedMetadata == nil {
                Section {
                    if let metadataIssue {
                        Label("Couldn\u{2019}t load \(providerName)\u{2019}s fields: \(metadataIssue)", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(WTheme.warning)
                        Button("Try again") { Task { await loadMetadata() } }
                    } else {
                        LabeledContent("Loading \(providerName) fields") { ProgressView() }
                    }
                } footer: {
                    Text("Settings named after \(providerName) fields are shown as saved until they load, and are kept unchanged.")
                }
            }
            Section("Sync") {
                WorkspaceFields(data: $config, fields: [
                    .init("create_contacts", "Create contacts", .toggle), .init("create_companies", "Create companies", .toggle),
                    .init("write_properties", "Write properties", .toggle)
                ])
                selectedValues("Deal pipelines", key: "deal_pipelines", data: $config, source: "pipelines")
                // Pipedrive's person fields already show on the contact; the web offers only the rest.
                let shown = metadata.rows("properties").filter { settings.text("provider") != "pipedrive" || $0.text("group_name") != "Person" }
                let unlisted = config.strings("display_properties").filter { name in !shown.contains { $0.text("name") == name } }
                let properties = shown.map { ($0.text("name"), $0.text("label", $0.text("name"))) } + unlisted.map { ($0, $0) }
                if metadata.rows("properties").isEmpty {
                    savedValues("Display properties", config.strings("display_properties"))
                } else {
                    WorkspaceChecks(title: "Display properties", options: properties, selected: $config.strings("display_properties"))
                }
                if tooManyDisplayed {
                    Label("Choose up to 40 display properties.", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                }
            }
            Section("Activity log") {
                let activity = ["sent", "replies", "bounces", "unsubscribes", "opens", "clicks", "meetings"]
                WorkspaceFields(data: $config.object("activity"), fields: activity.map { .init($0, $0.workspaceLabel, .toggle) })
            }
            Section("Positive replies") {
                let outcome = $config.object("positive_reply")
                if terms.hasLeadStatus { outcomeChoice("Lead status", key: "lead_status", data: outcome, source: "lead_statuses") }
                outcomeChoice(terms.lifecycle, key: "lifecycle_stage", data: outcome, source: "lifecycle_stages")
                if terms.pipedrive || outcome.wrappedValue.flag("create_lead") {
                    Toggle("Create a lead", isOn: outcome.flag("create_lead"))
                }
                Toggle("Create a deal", isOn: outcome.flag("create_deal"))
                if outcome.wrappedValue.flag("create_deal") {
                    WorkspaceDealStage(data: outcome, pipeline: "deal_pipeline_id", stage: "deal_stage_id")
                }
            }
            Section("Stop outreach") {
                let rules = $config.object("exit_rules")
                Toggle("When a deal is created", isOn: rules.flag("deal_created"))
                Toggle("When the contact opts out", isOn: rules.flag("opted_out"))
                selectedValues(terms.lifecycles, key: "lifecycle_stages", data: rules, source: "lifecycle_stages")
            }
            Section("Skip enrollment") {
                let guards = $config.object("guards")
                WorkspaceFields(data: guards, fields: [
                    .init("skip_open_deals", "Open deals", .toggle), .init("skip_opted_out", "Opted out", .toggle),
                    .init("skip_other_owners", "Another owner", .toggle)
                ])
                selectedValues(terms.lifecycles, key: "skip_lifecycle_stages", data: guards, source: "lifecycle_stages")
            }
            Section {
                if metadata.rows("properties").isEmpty {
                    if mapping.isEmpty { Text("No fields are mapped.").foregroundStyle(.secondary) }
                    ForEach(mapping.indices, id: \.self) { index in Text(mappingTitle(mapping[index])) }
                } else {
                    OrderedFields("mapping", rows: $mapping, limit: 100, initial: { ["direction": .string("both")] },
                                  title: { mappingTitle($0) },
                                  validate: { !$0.text("key").trimmedField.isEmpty && !$0.text("value").trimmedField.isEmpty }) { item in
                        CRMFieldMappingRow(item: item, fields: warmblyFields, properties: metadata.rows("properties"), provider: providerName)
                    }
                }
                if !duplicateKeys.isEmpty {
                    Label("Each Warmbly field can be mapped once. Remove the extra mapping for \(duplicateKeys.map(fieldLabel).joined(separator: ", ")).",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                }
            } header: {
                Text("Field mapping")
            } footer: {
                Text(loadedMetadata != nil && metadata.rows("properties").isEmpty
                     ? "\(providerName) listed no fields to map, so the saved mapping is kept as it is."
                     : "Email always matches contacts and is not remapped here.")
            }
            if settings.text("setup_completed_at").isEmpty { Toggle("Finish setup", isOn: $complete) }
        }
        .task {
            await loadMetadata()
            let keys: WorkspaceValue? = try? await env.api.get("contacts/custom-fields")
            customKeys = keys?.record.strings("data") ?? []
        }
        .crmWorkspaceBound()
    }

    private var providerName: String { CRMProviderName.label(settings.text("provider")) }

    private func loadMetadata() async {
        metadataIssue = nil
        do {
            let meta: WorkspaceDocument = try await env.api.get("crm/metadata")
            loadedMetadata = meta
        } catch is CancellationError {
        } catch {
            metadataIssue = error.localizedDescription
        }
    }

    private func fieldLabel(_ key: String) -> String { warmblyFields.first { $0.0 == key }?.1 ?? key }

    /// A provider-named setting as it is saved, when the provider's choices are not available to edit it.
    @ViewBuilder private func savedValues(_ title: String, _ values: [String]) -> some View {
        LabeledContent(title, value: values.isEmpty ? "None" : values.joined(separator: ", "))
    }

    @ViewBuilder private func outcomeChoice(_ title: String, key: String, data: Binding<WorkspaceDocument>, source: String) -> some View {
        let choices = metadata.rows(source).map { ($0.text("value"), $0.text("label", $0.text("value"))) }
        if choices.isEmpty {
            let value = data.wrappedValue.text(key)
            savedValues(title, value.isEmpty ? [] : [value])
        } else {
            WorkspaceFields(data: data, fields: [.init(key, title, .options([("", "Leave unchanged")] + choices))])
        }
    }

    /// The fields the web maps: the contact's own, then its custom fields, then anything already saved.
    private var warmblyFields: [(String, String)] {
        var options = CRMFieldMappingRow.contactFields
        options += customKeys.map { ("custom:" + $0, "Custom: " + $0) }
        for row in mapping where !row.text("key").isEmpty && !options.contains(where: { $0.0 == row.text("key") }) {
            options.append((row.text("key"), row.text("key")))
        }
        return options
    }

    private func mappingTitle(_ row: WorkspaceDocument) -> String {
        let field = warmblyFields.first { $0.0 == row.text("key") }?.1 ?? row.text("key")
        let property = metadata.rows("properties").first { $0.text("name") == row.text("value") }?.text("label") ?? row.text("value")
        let arrow = switch row.text("direction", "both") {
        case "push": "→"
        case "pull": "←"
        default: "↔"
        }
        return "\(field) \(arrow) \(property)"
    }

    @ViewBuilder private func selectedValues(_ title: String, key: String, data: Binding<WorkspaceDocument>, source: String) -> some View {
        let listed = metadata.rows(source).map { ($0.text("value"), $0.text("label", $0.text("value"))) }
        let unlisted = data.wrappedValue.strings(key).filter { value in !listed.contains { $0.0 == value } }
        if listed.isEmpty { savedValues(title, data.wrappedValue.strings(key)) }
        else { WorkspaceChecks(title: title, options: listed + unlisted.map { ($0, $0) }, selected: data.strings(key)) }
    }

    private func save() async throws {
        var next = config
        let original = config.object("field_map")
        let originalDirections = config.object("field_direction")
        var fields = original.only(kept)
        var directions = originalDirections.only(kept)
        for field in mapping {
            let key = field.text("key").trimmedField
            guard fields[key] == nil else { throw WorkspaceIssue("Choose one mapping for \(key).") }
            fields[key] = .string(field.text("value").trimmedField)
            directions[key] = field["direction"]
        }
        next["field_map"] = .object(fields)
        next["field_direction"] = .object(directions)
        let current: WorkspaceDocument = try await env.api.get("crm/settings")
        guard settings.text("updated_at") == current.text("updated_at"), current.text("provider") == settings.text("provider"),
              current.text("connection_id") == settings.text("connection_id") else {
            throw WorkspaceIssue("The CRM settings changed. Reopen this screen to review the latest version.")
        }
        try await env.api.change(.put, "crm/settings", ["config": .object(next), "complete_setup": .bool(complete)])
        saved()
    }
}


/// One mapping, chosen from the provider's own properties when it lists them.
private struct CRMFieldMappingRow: View {
    @Binding var item: WorkspaceDocument
    let fields: [(String, String)]
    let properties: [WorkspaceDocument]
    let provider: String

    static let contactFields = [("first_name", "First name"), ("last_name", "Last name"), ("company", "Company"), ("phone", "Phone")]

    private var property: WorkspaceDocument? { properties.first { $0.text("name") == item.text("value") } }
    private var readOnly: Bool { property?.flag("read_only") == true }

    private var propertyChoice: Binding<String> {
        Binding(get: { item.text("value") }, set: { name in
            item["value"] = .string(name)
            // A property the provider will not let anyone write can only flow into Warmbly.
            if properties.first(where: { $0.text("name") == name })?.flag("read_only") == true { item["direction"] = .string("pull") }
        })
    }

    var body: some View {
        Picker("Warmbly field", selection: $item.string("key")) {
            Text("Choose").tag("")
            ForEach(fields, id: \.0) { key, label in Text(label).tag(key) }
        }
        Picker("\(provider) field", selection: propertyChoice) {
            Text("Choose").tag("")
            if !item.text("value").isEmpty && property == nil {
                Text(item.text("value")).tag(item.text("value"))
            }
            ForEach(properties.indices, id: \.self) { index in
                let row = properties[index]
                Text(row.text("label", row.text("name")) + (row.flag("read_only") ? " (read-only)" : "")).tag(row.text("name"))
            }
        }
        .pickerStyle(.navigationLink)
        Picker("Direction", selection: $item.string("direction", default: "both")) {
            Text("Both ways, latest change wins").tag("both")
            Text("Warmbly to \(provider)").tag("push")
            Text("\(provider) to Warmbly").tag("pull")
        }
        if readOnly && item.text("direction", "both") != "pull" {
            Label("\(provider) does not let anyone write this field, so only \(provider) to Warmbly works.", systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(WTheme.warning)
        }
    }
}

/// What is waiting to reach the CRM, what failed and why, and when each pull from it last ran.
private struct CRMSyncView: View {
    @Environment(AppEnvironment.self) private var env
    let provider: String

    private var terms: CRMProviderTerms { CRMProviderTerms(id: provider) }

    // What each pull is called, where the object name alone would not say.
    private static let cursorLabels = ["webhooks": "Instant updates", "fields": "Warmbly fields", "persons": "People"]

    var body: some View {
        WorkspaceScreen("CRM sync", .init("crm/sync", key: "failures")) { page, load in
            let health = page.root
            let manage = env.session.canAct(.manageSettings)
            Section {
                let counts = health.object("counts")
                ForEach([("contacts", terms.pipedrive ? "People linked" : "Contacts linked"), ("deals", "Deals"),
                         ("tasks", terms.pipedrive ? "Activities" : "Tasks"), ("pipelines", "Pipelines"),
                         ("owners", terms.owners.capitalized)], id: \.0) { key, label in
                    LabeledContent(label, value: counts.int(key).formatted())
                }
            } header: {
                Text("Mirrored from \(terms.name)")
            } footer: {
                Text("Warmbly sends its changes to \(terms.name) as they happen and pulls \(terms.name)\u{2019}s changes back on its own.")
            }
            Section("Changes") {
                LabeledContent("Waiting", value: health.int("pending").formatted())
                LabeledContent("Failed") {
                    Text(health.int("failed").formatted()).foregroundStyle(health.int("failed") > 0 ? WTheme.negative : .secondary)
                }
                LabeledContent("Synced in the last 24 hours", value: health.int("done_24h").formatted())
                if let last = Self.date(health.text("last_synced_at")) {
                    LabeledContent("Last synced", value: last.formatted(.relative(presentation: .named)))
                }
                if manage {
                    WorkspaceButton("Sync now", symbol: "arrow.triangle.2.circlepath", confirmation: "Run CRM synchronization with \(terms.name) now?") {
                        try await env.api.change(.post, "crm/sync")
                        load.reload()
                    }
                }
            }
            let cursors = health.rows("cursors")
            if !cursors.isEmpty {
                Section("Pulled from \(terms.name)") {
                    ForEach(cursors.indices, id: \.self) { index in
                        let cursor = cursors[index]
                        let type = cursor.text("object_type")
                        VStack(alignment: .leading, spacing: 4) {
                            LabeledContent(Self.cursorLabels[type] ?? type.workspaceLabel) {
                                Text(Self.date(cursor.text("last_run_at")).map { $0.formatted(.relative(presentation: .named)) } ?? "Not yet")
                            }
                            if let through = Self.date(cursor.text("cursor_at")) {
                                Text("Changes read through \(through.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            if !cursor.text("last_error").isEmpty {
                                Label(cursor.text("last_error"), systemImage: "exclamationmark.triangle")
                                    .font(.footnote).foregroundStyle(WTheme.negative)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            Section("Did not reach \(terms.name)") {
                if page.rows.isEmpty {
                    Label("Nothing failed. Everything Warmbly changed is in \(terms.name).", systemImage: "checkmark.circle")
                        .foregroundStyle(WTheme.positive)
                } else {
                    WorkspaceRows(page.rows, empty: "") { job in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(job.text("subject", job.text("kind").workspaceLabel)).font(.body.weight(.medium))
                            if !job.text("last_error").isEmpty {
                                Text(job.text("last_error")).font(.footnote).foregroundStyle(WTheme.negative).textSelection(.enabled)
                            }
                            let tried = job.int("attempts") == 1 ? "Tried once" : "Tried \(job.int("attempts")) times"
                            let when = Self.date(job.text("updated_at")).map { " · " + $0.formatted(.relative(presentation: .named)) } ?? ""
                            Text(tried + when).font(.caption).foregroundStyle(.secondary)
                            if manage { decisions(ids: [job.recordID], load: load) }
                        }
                        .padding(.vertical, 2)
                    }
                }
                if manage && !page.rows.isEmpty { decisions(ids: [], load: load, count: health.int("failed", page.rows.count)) }
            }
        }
        .crmWorkspaceBound()
    }

    private static func date(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    @ViewBuilder private func decisions(ids: [String], load: WorkspaceLoad, count: Int = 1) -> some View {
        let all = ids.isEmpty
        WorkspaceButton(all ? "Retry all failures" : "Retry", symbol: "arrow.counterclockwise",
                        confirmation: all ? "Retry every failed change with \(terms.name)?" : "Retry this change with \(terms.name)?") {
            try await env.api.change(.post, "crm/sync/retry", ["ids": .strings(ids)])
            load.reload()
        }
        WorkspaceButton(all ? "Discard all failures" : "Discard", symbol: "trash", destructive: true,
                        confirmation: all ? "Discard \(count.formatted()) failed changes? They will not be sent to \(terms.name)."
                                          : "Discard this change? It will not be sent to \(terms.name).") {
            try await env.api.change(.post, "crm/sync/discard", ["ids": .strings(ids)])
            load.reload()
        }
    }
}

private struct CRMOwnersView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        WorkspaceScreen("Owners", .init("crm/owners")) { page, load in
            WorkspaceRows(page.rows, empty: "No owners available.") { owner in
                let label = WorkspaceRow(owner.displayTitle, owner.text("email"), value: owner.flag("user_pinned") ? "Pinned" : "Automatic")
                if env.session.canAct(.manageSettings) {
                    NavigationLink {
                        WorkspaceForm("Match owner", method: .put, path: "crm/owners/\(owner.text("external_id"))",
                                      initial: owner, fields: [.init("user_id", "Member", .one(.members))]) { _ in load.reload() }
                    } label: { label }
                } else { label }
            }
        }
    }
}

private struct CRMBackfill: View {
    @Environment(AppEnvironment.self) private var env
    @State private var data: WorkspaceDocument = [:]
    @State private var queued = false
    var body: some View {
        WorkspaceScreen("Copy existing records", .init("crm/backfill")) { page, _ in
            Section("Available to copy") { WorkspaceBreakdown(record: page.root) }
            if queued { Label("Copy queued", systemImage: "checkmark.circle") }
            else {
                Section {
                    WorkspaceFields(data: $data, fields: ["deals", "tasks", "notes"].map { .init($0, $0.workspaceLabel, .toggle) })
                    WorkspaceButton("Copy to CRM", confirmation: "Copy the selected records from Warmbly to your connected CRM?") {
                        try await env.api.change(.post, "crm/backfill", data)
                        queued = true
                    }.disabled(!data.values.contains(.bool(true)))
                }
            }
        }
    }
}

private struct CRMListsView: View {
    @State private var query = ""
    @State private var search = ""
    var body: some View {
        WorkspaceScreen("CRM lists", .init("crm/lists", query: ["q": query])) { page, _ in
            WorkspaceRows(page.rows, empty: "No lists found.") { list in
                NavigationLink { CRMImportView(list: list) } label: {
                    WorkspaceRow(list.displayTitle, list.flag("dynamic") ? "Dynamic" : "Static", value: list.text("size"))
                }
            }
        }
        .searchable(text: $search)
        .onSubmit(of: .search) { query = search.trimmedField }
        .onChange(of: search) { if search.isEmpty { query = "" } }
    }
}

/// Previews who a list import includes and skips, then creates a draft finished in the regular contact import review.
private struct CRMImportView: View {
    @Environment(AppEnvironment.self) private var env
    let list: WorkspaceDocument
    @State private var guards = true
    @State private var jobID: String?

    var body: some View {
        let data: WorkspaceDocument = ["list_id": .string(list.text("external_id")), "apply_guards": .bool(guards)]
        WorkspaceScreen("Preview list", .init("crm/lists/preview", search: data)) {
            Section {
                Toggle("Apply enrollment rules", isOn: $guards)
                    .disabled(jobID != nil)
            } footer: {
                Text("Enrollment rules leave out contacts with open deals, opt-outs and the lifecycle stages chosen in sync settings.")
            }
        } content: { page, _ in
            let preview = page.root
            Section(preview.text("list_name", list.displayTitle)) {
                LabeledContent("In the list", value: preview.int("total").formatted())
                LabeledContent("Would be imported", value: preview.int("included").formatted())
                ForEach(preview.rows("skipped").indices, id: \.self) { index in
                    let skip = preview.rows("skipped")[index]
                    LabeledContent("Left out: " + skip.text("label", skip.text("reason").workspaceLabel), value: skip.int("count").formatted())
                }
                if preview.flag("truncated") {
                    Label("The list is larger than one import takes, so only the first part is imported.", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            }
            if !preview.rows("sample").isEmpty {
                Section("Sample") {
                    ForEach(preview.rows("sample").indices, id: \.self) { index in
                        let person = preview.rows("sample")[index]
                        WorkspaceRow(person.displayTitle, [person.text("email"), person.text("company")].filter { !$0.isEmpty }.joined(separator: " · "),
                                     symbol: "person.crop.circle")
                    }
                }
            }
            Section {
                if let jobID {
                    Label("Draft import created", systemImage: "checkmark.circle.fill").foregroundStyle(WTheme.positive)
                    // The draft is finished in the regular import review: map the columns, then start it.
                    if !jobID.isEmpty, env.session.can(.viewContacts) {
                        NavigationLink("Review import") { ContactImportDetails(id: jobID) }
                        Text("Map the columns, then start it. Nothing is imported until you do.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        NavigationLink("Review the import in Contact data") { ContactDataView() }
                        Text("Open the newest draft in Import history to map columns and start it.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else if env.session.canAct(.manageContacts) {
                    WorkspaceButton("Create import draft", symbol: "square.and.arrow.down",
                                    confirmation: "Create a contact import from “\(preview.text("list_name", list.displayTitle))” with \(preview.int("included").formatted()) contacts? Nothing is imported until you start it.") {
                        jobID = try await env.api.change(.post, "crm/lists/import", data).record.text("import_id")
                    }
                    .disabled(preview.int("included") == 0)
                }
            }
        }
        .crmWorkspaceBound()
    }
}

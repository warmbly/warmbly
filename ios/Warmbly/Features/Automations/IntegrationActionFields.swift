import SwiftUI

/// Settings for a connection-backed action, shared by automation steps and Integrations' event rules.
struct IntegrationActionFields: View {
    static let supported = [
        "slack.notify", "discord.notify", "hubspot.upsert_contact", "pipedrive.upsert_person",
        "salesforce.upsert_contact", "close.upsert_lead", "webhook.ping", "clay.send_row"
    ]
    @Environment(AppEnvironment.self) private var env
    let action: String
    @Binding var data: WorkspaceDocument
    /// Event keys offered for insertion into message templates; empty hides the menu.
    var variables: [String]
    /// The connection the action runs on, for lookups the server can answer for it; empty keeps raw ids.
    var connectionID: String
    @State private var lookups = IntegrationLookups()

    init(action: String, data: Binding<WorkspaceDocument>, variables: [String] = [], connectionID: String = "") {
        self.action = action
        _data = data
        self.variables = variables
        self.connectionID = connectionID
    }

    private var provider: String { String(action.split(separator: ".").first ?? "") }

    var body: some View {
        if action.hasSuffix(".notify") || action == "webhook.ping" {
            Section {
                if action == "slack.notify" {
                    WorkspaceFields(data: $data, fields: [.init("channel", "Channel", required: true)])
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(action == "webhook.ping" ? "Webhook URL *" : "Webhook URL (optional)")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        SecureField(action == "webhook.ping" ? "https://" : "Uses the connection's webhook", text: $data.string("url"))
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .privacySensitive()
                    }
                    .padding(.vertical, 4)
                }
                AutomationTemplateField(label: "Message template", text: $data.string("message_template"), variables: variables, long: true,
                                        prompt: "Leave empty for the standard message")
            } header: {
                Text("Message")
            } footer: {
                Text(action == "webhook.ping" ? "Webhook URLs act as passwords and stay hidden. Private and local addresses are refused."
                    : "Use {{.key}} to include event values.")
            }
        } else if action == "clay.send_row" {
            Section {
                SecureField("Uses the table saved on the connection", text: $data.string("url"))
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .privacySensitive()
                    .accessibilityLabel("Clay table webhook URL")
            } header: {
                Text("Clay table")
            } footer: {
                Text("Leave empty to send to the table saved on the connection. The URL stays hidden.")
            }
        } else {
            crmDestination
                .task(id: "\(provider)|\(connectionID)") { await lookups.load(env.api, provider: provider, connectionID: connectionID) }
            Section {
                IntegrationMappingFields(rows: $data.rows("field_map"),
                                         externalFields: lookups.object(data.text("target_object"))?.rows("external_fields") ?? [],
                                         warmblyFields: lookups.object(data.text("target_object"))?.rows("warmbly_fields") ?? [])
            } header: {
                Text("Field mapping")
            } footer: {
                Text("Overrides the connection's default mapping for this step.")
            }
        }
    }

    @ViewBuilder private var crmDestination: some View {
        let objects = lookups.objects
        let object = lookups.object(data.text("target_object"))
        let dedupe = object?.strings("dedupe_keys") ?? []
        Section {
            if objects.isEmpty {
                WorkspaceFields(data: $data, fields: [.init("target_object", "Object")])
            } else {
                LookupPicker("Object", value: $data.string("target_object"), empty: "Default",
                             options: objects.map { ($0.text("name"), $0.text("label", $0.text("name").workspaceLabel)) })
            }
            WorkspaceFields(data: $data, fields: [
                .init("dedupe_key", "Match by", .options([("", "Default")] + Self.including(data.text("dedupe_key"),
                                                                                             in: (dedupe.isEmpty ? ["email", "domain"] : dedupe).map { ($0, $0.workspaceLabel) }))),
                .init("write_policy", "Write policy", .options([("", "Default"), ("create_update", "Create or update"),
                                                               ("create_only", "Create only"), ("update_only", "Update only")])),
                .init("overwrite_non_empty", "Replace existing values", .toggle)
            ])
            if lookups.pipelines.isEmpty {
                LookupText("Pipeline", value: $data.string("pipeline_id"), prompt: "Provider pipeline ID")
            } else {
                LookupPicker("Pipeline", value: $data.string("pipeline_id"), empty: "Default", options: lookups.pipelines)
            }
            LookupText("Stage", value: $data.string("stage_id"), prompt: "Provider stage ID")
            WorkspaceFields(data: $data.object("owner"), fields: [
                .init("mode", "Assign owner", .options([("", "Default"), ("fixed", "Specific owner"), ("provider", "Provider rules")]))
            ])
            if data.object("owner").text("mode") == "fixed" {
                if lookups.owners.isEmpty {
                    LookupText("Owner", value: $data.object("owner").string("value"), prompt: "Provider owner ID")
                } else {
                    LookupPicker("Owner", value: $data.object("owner").string("value"), empty: "Choose", options: lookups.owners)
                }
            }
        } header: {
            Text("Destination")
        } footer: {
            Text(lookups.linked ? "Pipelines and owners come from the CRM connected to this workspace."
                : "Enter ids as they appear in the provider. Warmbly can list them only for the workspace's connected CRM.")
        }
    }

    /// Keeps a stored value the list doesn't know, so opening the step never changes it.
    static func including(_ value: String, in options: [(String, String)]) -> [(String, String)] {
        value.isEmpty || options.contains(where: { $0.0 == value }) ? options : options + [(value, value)]
    }
}

/// A provider's capability descriptor and, for the connected CRM, its pipelines and owners; anything unanswered stays empty.
@MainActor @Observable
final class IntegrationLookups {
    private(set) var objects: [WorkspaceDocument] = []
    private(set) var pipelines: [(String, String)] = []
    private(set) var owners: [(String, String)] = []
    private(set) var linked = false
    private var loadedKey: String?

    func object(_ name: String) -> WorkspaceDocument? {
        objects.first { $0.text("name") == name } ?? (name.isEmpty ? objects.first : nil)
    }

    func load(_ api: APIClient, provider: String, connectionID: String) async {
        let key = provider + "|" + connectionID
        guard loadedKey != key else { return }
        loadedKey = key
        if let catalog: WorkspaceValue = try? await api.get("integrations/catalog") {
            let entry = catalog.record.rows("catalog").first { $0.text("provider") == provider }
            objects = entry?.object("capability").rows("objects") ?? []
        }
        guard !connectionID.isEmpty, let settings: WorkspaceDocument = try? await api.get("crm/settings"),
              settings.text("connection_id") == connectionID, settings.text("provider") == provider else {
            linked = false
            pipelines = []
            owners = []
            return
        }
        linked = true
        if let metadata: WorkspaceDocument = try? await api.get("crm/metadata") {
            pipelines = metadata.rows("pipelines").map { ($0.text("value"), $0.text("label", $0.text("value"))) }.filter { !$0.0.isEmpty }
        }
        if let page: WorkspaceDocument = try? await api.get("crm/owners") {
            owners = page.rows("data").filter { !$0.flag("archived") }.map { owner in
                let name = [owner.text("first_name"), owner.text("last_name")].joined(separator: " ").trimmedField
                return (owner.text("external_id"), name.isEmpty ? owner.text("email", owner.text("external_id")) : name)
            }.filter { !$0.0.isEmpty }
        }
    }
}

/// A provider id chosen from a list, with a way to type one the list doesn't have.
struct LookupPicker: View {
    let label: String
    @Binding var value: String
    let empty: String
    let options: [(String, String)]
    @State private var typing = false

    init(_ label: String, value: Binding<String>, empty: String, options: [(String, String)]) {
        self.label = label
        _value = value
        self.empty = empty
        self.options = options
    }

    var body: some View {
        let known = options.contains { $0.0 == value }
        Picker(label, selection: Binding(get: { typing ? "\u{0}custom" : value }, set: { next in
            if next == "\u{0}custom" { typing = true } else { typing = false; value = next }
        })) {
            Text(empty).tag("")
            if !value.isEmpty, !known { Text("ID \(value)").tag(value) }
            ForEach(options.indices, id: \.self) { index in Text(options[index].1).tag(options[index].0) }
            Text("Enter an ID…").tag("\u{0}custom")
        }
        if typing {
            LookupText(label, value: $value, prompt: "Provider \(label.lowercased()) ID")
        }
    }
}

/// A raw provider id, kept verbatim.
struct LookupText: View {
    let label: String
    @Binding var value: String
    let prompt: String

    init(_ label: String, value: Binding<String>, prompt: String) {
        self.label = label
        _value = value
        self.prompt = prompt
    }

    var body: some View {
        LabeledContent(label) {
            TextField(prompt, text: $value)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.body.monospaced())
        }
    }
}

struct IntegrationMappingFields: View {
    @Binding var rows: [WorkspaceDocument]
    /// The provider's destination fields and Warmbly's source fields, when the server describes them.
    var externalFields: [WorkspaceDocument] = []
    var warmblyFields: [WorkspaceDocument] = []

    var body: some View {
        OrderedFields("mapping", rows: $rows, initial: { ["transform": .string("none")] }, title: {
            $0.firstText(["warmbly_field", "static_value"]) + " → " + $0.text("external_field")
        }, validate: {
            !$0.text("external_field").trimmedField.isEmpty &&
                !$0.text($0.text("transform") == "static" ? "static_value" : "warmbly_field").trimmedField.isEmpty
        }) { field in
            if externalFields.isEmpty {
                WorkspaceFields(data: field, fields: [.init("external_field", "Destination field", required: true)])
            } else {
                LookupPicker("Destination field *", value: field.string("external_field"), empty: "Choose",
                             options: externalFields.map { ($0.text("key"), $0.text("label", $0.text("key"))) })
            }
            WorkspaceFields(data: field, fields: [
                .init("transform", "Transform", .options([("none", "None"), ("static", "Fixed value"), ("uppercase", "Uppercase"),
                                                         ("lowercase", "Lowercase"), ("trim", "Trim spaces")]))
            ])
            if field.wrappedValue.text("transform") == "static" {
                WorkspaceFields(data: field, fields: [.init("static_value", "Fixed value", required: true)])
            } else if warmblyFields.isEmpty {
                WorkspaceFields(data: field, fields: [.init("warmbly_field", "Warmbly field", required: true)])
            } else {
                LookupPicker("Warmbly field *", value: field.string("warmbly_field"), empty: "Choose",
                             options: warmblyFields.map { ($0.text("key"), $0.text("label", $0.text("key"))) })
            }
        }
    }
}

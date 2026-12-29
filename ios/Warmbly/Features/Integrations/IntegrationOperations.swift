import SwiftUI

/// The default push field map for one capability object.
struct IntegrationFieldMappingsView: View {
    let connectionID: String
    let object: WorkspaceDocument
    let editable: Bool
    @State private var editing: [WorkspaceDocument]?

    private var path: String { "integrations/connections/\(connectionID)/field-mappings" }

    var body: some View {
        WorkspaceScreen("Field mapping", .init(path, key: "mappings")) { page, _ in
            let rows = Self.defaults(page.rows, object: object.text("name"))
            Section {
                WorkspaceRows(rows, empty: "Nothing is mapped yet, so only the provider's defaults are sent.") { row in
                    WorkspaceRow(label(row.text("external_field"), in: "external_fields"),
                                 row.text("transform") == "static"
                                     ? "Always “\(row.text("static_value"))”"
                                     : label(row.text("warmbly_field"), in: "warmbly_fields") + transformNote(row.text("transform")),
                                 symbol: "arrow.right")
                }
                if editable {
                    Button(rows.isEmpty ? "Add mappings" : "Edit mappings", systemImage: "pencil") {
                        editing = rows.map { $0.only(["warmbly_field", "external_field", "transform", "static_value"]) }
                    }
                    .buttonStyle(.borderless)
                }
            } header: {
                Text(object.text("label", "Records"))
            } footer: {
                if !object.strings("required").isEmpty {
                    Text("Required by the provider: " + object.strings("required").map { label($0, in: "external_fields") }.joined(separator: ", "))
                }
            }
        }
        .sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            NavigationStack {
                IntegrationFieldMapEditor(path: path, object: object, rows: editing ?? [])
            }
        }
    }

    /// The rows the web editor treats as the connection's default map for this object.
    static func defaults(_ rows: [WorkspaceDocument], object: String) -> [WorkspaceDocument] {
        rows.filter {
            $0.text("object_name") == object && $0.text("subscription_id").isEmpty && ($0.text("direction").isEmpty || $0.text("direction") == "push")
        }
    }

    private func label(_ key: String, in list: String) -> String {
        object.rows(list).first { $0.text("key") == key }?.text("label", key) ?? key
    }

    private func transformNote(_ transform: String) -> String {
        ["uppercase", "lowercase", "trim"].contains(transform) ? " · \(transform.workspaceLabel)" : ""
    }
}

private struct IntegrationFieldMapEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let path: String
    let object: WorkspaceDocument
    @State var rows: [WorkspaceDocument]
    @State private var discarding = false
    private let original: [WorkspaceDocument]

    init(path: String, object: WorkspaceDocument, rows: [WorkspaceDocument]) {
        self.path = path
        self.object = object
        _rows = State(initialValue: rows)
        original = rows
    }

    private var missing: [String] {
        let mapped = Set(rows.map { $0.text("external_field") })
        return object.strings("required").filter { !mapped.contains($0) }
    }

    private var externalOptions: [(String, String)] {
        object.rows("external_fields").map { ($0.text("key"), $0.text("label", $0.text("key"))) }
    }

    private var warmblyOptions: [(String, String)] {
        object.rows("warmbly_fields").map { ($0.text("key"), $0.text("label", $0.text("key"))) }
    }

    var body: some View {
        WorkspaceEditor("Field mapping", valid: rows.allSatisfy(Self.complete)) {
            let mappings: [WorkspaceDocument] = rows.map { row in
                let fixed = row.text("transform") == "static"
                return [
                    "external_field": .string(row.text("external_field").trimmedField),
                    "warmbly_field": .string(fixed ? "" : row.text("warmbly_field").trimmedField),
                    "transform": .string(row.text("transform", "none")),
                    "static_value": .string(fixed ? row.text("static_value") : "")
                ]
            }
            _ = try await env.api.change(.put, path, ["object": .string(object.text("name")), "mappings": .records(mappings)])
        } content: {
            Section {
                OrderedFields("mapping", rows: $rows, initial: { ["transform": .string("none")] }, title: { row in
                    let source = row.text("transform") == "static" ? "“\(row.text("static_value"))”" : name(row.text("warmbly_field"), warmblyOptions)
                    return source + " → " + name(row.text("external_field"), externalOptions)
                }, validate: Self.complete) { row in
                    mappingFields(row)
                }
            } footer: {
                if !missing.isEmpty {
                    Text("Still unmapped and required: " + missing.map { name($0, externalOptions) }.joined(separator: ", "))
                        .foregroundStyle(WTheme.warning)
                } else {
                    Text("Saving replaces this object's whole map.")
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { if rows != original { discarding = true } else { dismiss() } }
                    .confirmationDialog("Discard your mapping changes?", isPresented: $discarding, titleVisibility: .visible) {
                        Button("Discard", role: .destructive) { dismiss() }
                        Button("Keep editing", role: .cancel) {}
                    }
            }
        }
        .interactiveDismissDisabled(rows != original)
    }

    @ViewBuilder private func mappingFields(_ row: Binding<WorkspaceDocument>) -> some View {
        let fixed = row.wrappedValue.text("transform") == "static"
        if object.flag("dynamic_fields") || externalOptions.isEmpty {
            WorkspaceFields(data: row, fields: [.init("external_field", "Destination field", required: true)])
            if !externalOptions.isEmpty {
                Menu("Pick a known field") {
                    ForEach(externalOptions, id: \.0) { key, label in
                        Button(label) { row.wrappedValue["external_field"] = .string(key) }
                    }
                }
            }
        } else {
            WorkspaceFields(data: row, fields: [.init("external_field", "Destination field", .options(externalOptions), required: true)])
        }
        WorkspaceFields(data: row, fields: [.init("transform", "Transform", .options([
            ("none", "As is"), ("static", "Fixed value"), ("uppercase", "Uppercase"), ("lowercase", "Lowercase"), ("trim", "Trim spaces")
        ]))])
        if fixed {
            WorkspaceFields(data: row, fields: [.init("static_value", "Fixed value", required: true)])
        } else if warmblyOptions.isEmpty {
            WorkspaceFields(data: row, fields: [.init("warmbly_field", "Warmbly field", required: true)])
        } else {
            WorkspaceFields(data: row, fields: [.init("warmbly_field", "Warmbly field", .options(warmblyOptions), required: true)])
        }
    }

    private static func complete(_ row: WorkspaceDocument) -> Bool {
        guard !row.text("external_field").trimmedField.isEmpty else { return false }
        return row.text("transform") == "static"
            ? !row.text("static_value").trimmedField.isEmpty
            : !row.text("warmbly_field").trimmedField.isEmpty
    }

    private func name(_ key: String, _ options: [(String, String)]) -> String {
        options.first { $0.0 == key }?.1 ?? (key.isEmpty ? "Choose" : key)
    }
}

/// Upserts chosen contacts into a CRM by email, frozen for review and sent through the shared keyed push.
struct IntegrationPushView: View {
    @Environment(AppEnvironment.self) private var env
    let connection: WorkspaceDocument
    let name: String
    @State private var contacts: [String] = []
    @State private var review: ContactSelectionGrant?
    @State private var notice: String?

    private static let limit = ContactCRMPushSheet.limit

    var body: some View {
        Form {
            Section {
                WorkspaceSelection(title: "Contacts", source: .contacts, multiple: true, selected: $contacts)
                Button("Review push of \(contacts.count) contact\(contacts.count == 1 ? "" : "s")", systemImage: "arrow.up.right.circle") { freeze() }
                    .frame(minHeight: 44)
                    .disabled(contacts.isEmpty || contacts.count > Self.limit || !IntegrationAccess.canOperate(env.session))
            } footer: {
                Text(contacts.count > Self.limit
                     ? "Choose at most \(Self.limit) contacts in one push."
                     : "Records are matched by email, so pushing again updates them instead of making duplicates.")
            }
            if let notice {
                Section { Text(notice).foregroundStyle(WTheme.warning) }
            }
        }
        .navigationTitle("Push to \(name)")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $review) { grant in
            ContactCRMPushSheet(grant: grant, fixedConnectionID: connection.recordID) { accepted in
                if accepted { contacts = [] }
            }
        }
        .onChange(of: env.session.currentOrgID) { contacts = []; review = nil; notice = nil }
    }

    /// Freezes the picked contacts for the member, workspace and access on screen.
    private func freeze() {
        guard let owner = env.session.workspaceOwner else {
            notice = "No workspace is open, so nothing can be pushed."
            return
        }
        let target = ContactActionTarget(owner: owner, selection: ContactSelection(contacts: contacts), count: contacts.count)
        notice = nil
        review = ContactSelectionGrant(contacts: target, session: env.session)
    }
}

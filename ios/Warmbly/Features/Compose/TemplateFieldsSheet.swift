import SwiftUI

/// Fills a template's `{{.Field}}` tokens via `POST /templates/:id/render` before inserting, from typed or contact values only.
struct TemplateFieldsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let template: EmailTemplate
    /// The contact the server matched to the exact recipient address, if any; never applied unasked.
    var contact: Contact?
    var render: ([String: String]) async throws -> TemplateRenderResult
    var onInsert: (TemplateRenderResult) -> Void
    /// Inserts the template as written, tokens included.
    var onInsertUnfilled: () -> Void

    @State private var values: [String: String] = [:]
    @State private var rendering = false
    @State private var error: String?

    private var fields: [String] { template.mergeFields }

    private var missing: [String] {
        fields.filter { (values[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Tokens the renderer leaves empty or never touches, said before anything is inserted.
    private var issues: [TemplateVariables.Issue] {
        let text = [template.subject, template.bodyPlain, template.bodyHTML].compactMap { $0 }.joined(separator: "\n")
        return TemplateVariables.issues(in: text, custom: nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(fields, id: \.self) { field in
                        LabeledContent(EmailTemplate.fieldLabel(field)) {
                            TextField("{{.\(field)}}", text: binding(field))
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(field.lowercased() == "email" ? .never : .words)
                                .autocorrectionDisabled()
                        }
                    }
                } header: {
                    Text("Fill in \"\(template.name)\"")
                } footer: {
                    Text("Emails written here are sent as typed, so each field needs a value. Nothing is filled in for you.")
                }
                if let contact, hasContactValues(contact) {
                    Section {
                        Button {
                            useContact(contact)
                        } label: {
                            Label("Use details from \(contactLabel(contact))", systemImage: "person.crop.circle")
                        }
                    } footer: {
                        Text("Fills empty fields from the contact saved for this recipient. You can change any of them.")
                    }
                }
                if !issues.isEmpty {
                    Section("Won't fill in") {
                        ForEach(issues) { issue in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(issue.token).font(.footnote.monospaced())
                                Text(issue.message).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let error {
                    Section {
                        Text(error).font(.footnote).foregroundStyle(WTheme.negative)
                    }
                }
                Section {
                    Button("Insert without filling in") {
                        onInsertUnfilled()
                        dismiss()
                    }
                } footer: {
                    Text("The fields stay in the email as {{.Field}} and reach the recipient that way unless you edit them.")
                }
            }
            .navigationTitle("Template fields")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if rendering {
                        ProgressView()
                    } else {
                        Button("Insert") { Task { await insert() } }
                            .disabled(!missing.isEmpty)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(rendering)
    }

    private func binding(_ field: String) -> Binding<String> {
        Binding(get: { values[field] ?? "" }, set: { values[field] = $0 })
    }

    private func insert() async {
        guard missing.isEmpty, !rendering else { return }
        rendering = true
        error = nil
        defer { rendering = false }
        let filled = values.filter { fields.contains($0.key) }
            .mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        do {
            let rendered = try await render(filled)
            onInsert(rendered)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Contact

    private func contactValue(_ contact: Contact, for field: String) -> String? {
        let value: String?
        switch field.lowercased() {
        case "firstname", "first_name": value = contact.firstName
        case "lastname", "last_name": value = contact.lastName
        case "email": value = contact.email
        case "company": value = contact.company
        case "phone": value = contact.phone
        default:
            value = contact.customFields?.first { $0.key.caseInsensitiveCompare(field) == .orderedSame }?.value
        }
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private func hasContactValues(_ contact: Contact) -> Bool {
        fields.contains { contactValue(contact, for: $0) != nil }
    }

    /// Only fills what is empty, so nothing the member typed is overwritten.
    private func useContact(_ contact: Contact) {
        for field in fields where (values[field] ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            if let value = contactValue(contact, for: field) { values[field] = value }
        }
    }

    private func contactLabel(_ contact: Contact) -> String {
        let name = [contact.firstName, contact.lastName].compactMap { $0 }.joined(separator: " ")
        return name.trimmingCharacters(in: .whitespaces).isEmpty ? (contact.email ?? "this contact") : name
    }
}

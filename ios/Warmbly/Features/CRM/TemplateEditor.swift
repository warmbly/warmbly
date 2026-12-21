import SwiftUI

/// `POST /templates` and `PATCH /templates/:id`; nil fields are left out, so an edit sends only what changed.
private struct TemplateWriteBody: Encodable {
    var name: String?
    var subject: String?
    var bodyHTML: String?
    var bodyPlain: String?

    enum CodingKeys: String, CodingKey {
        case name, subject
        case bodyHTML = "body_html"
        case bodyPlain = "body_plain"
    }
}

/// Creates or edits a reply template in a sheet with the shared email editor, variables, local preview and copy review; asks before discarding changes.
struct TemplateEditorSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let original: EmailTemplate?
    let saved: (EmailTemplate) -> Void

    @State private var name: String
    @State private var subject: String
    @State private var html: String
    @State private var plain: String
    @State private var starter: TemplateStarter?
    @State private var pendingStarter: TemplateStarter?
    @State private var catalog = CampaignFieldCatalog()
    @State private var customLoaded = false
    @State private var action = WorkspaceAction()
    @State private var confirmDiscard = false
    @State private var showSamples = true
    @State private var done = false

    private static let nameLimit = 255

    init(template: EmailTemplate? = nil, saved: @escaping (EmailTemplate) -> Void = { _ in }) {
        original = template
        self.saved = saved
        _name = State(initialValue: template?.name ?? "")
        _subject = State(initialValue: template?.subject ?? "")
        _html = State(initialValue: template?.bodyHTML ?? "")
        _plain = State(initialValue: template?.bodyPlain ?? "")
    }

    private var isNew: Bool { original == nil }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameTooLong: Bool { trimmedName.count > Self.nameLimit }
    private var valid: Bool { !trimmedName.isEmpty && !nameTooLong }

    private var dirty: Bool {
        name != (original?.name ?? "") || subject != (original?.subject ?? "")
            || html != (original?.bodyHTML ?? "") || plain != (original?.bodyPlain ?? "")
    }

    private var draft: WorkspaceDocument {
        ["name": .string(name), "subject": .string(subject), "body_html": .string(html), "body_plain": .string(plain)]
    }

    private var insertions: [EmailEditorInsertion] { TemplateVariables.insertions(custom: catalog.custom) }

    var body: some View {
        NavigationStack {
            Form {
                if isNew { startersSection }
                Section {
                    TextField("Template name", text: $name)
                        .textInputAutocapitalization(.sentences)
                    HStack(alignment: .firstTextBaseline) {
                        TextField("Subject", text: $subject, axis: .vertical)
                        variableMenu { subject += $0 }
                    }
                } header: {
                    Text("Template")
                } footer: {
                    if nameTooLong {
                        Text("Names can be up to \(Self.nameLimit) characters.").foregroundStyle(WTheme.negative)
                    } else {
                        Text("Teammates find it by name from the reply composer and the campaign editor.")
                    }
                }
                Section {
                    NativeEmailEditor(plain: $plain, html: $html, title: "Body", insertions: insertions, showLibrary: true,
                                      placeholder: "Write the reply this template sends",
                                      toPlain: { EmailPlainText.outreach(html: $0) })
                } footer: {
                    Text("Formatting, links and images from the image library are kept. Variables stay as placeholders until someone using the template fills them in from the composer.")
                }
                TemplateVariableReview(content: draft, custom: customLoaded ? catalog.custom : nil)
                Section {
                    Toggle("Fill in sample values", isOn: $showSamples)
                    TemplatePreview(content: preview)
                } header: {
                    Text("Preview")
                }
                ContentReview(data: draft, applySubject: { subject = $0 })
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(isNew ? "New template" : "Edit template")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if dirty { confirmDiscard = true } else { dismiss() }
                    }
                    .confirmationDialog("Discard your changes to this template?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                        Button("Discard changes", role: .destructive) { dismiss() }
                        Button("Keep editing", role: .cancel) {}
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Create" : "Save") { save() }
                        .disabled(!valid || (!isNew && !dirty) || action.busy || done)
                }
            }
            .confirmationDialog("Replace your draft with this starter?", isPresented: Binding(
                get: { pendingStarter != nil }, set: { if !$0 { pendingStarter = nil } }
            ), titleVisibility: .visible, presenting: pendingStarter) { item in
                Button("Use \(item.label)") { apply(item) }
                Button("Keep my draft", role: .cancel) {}
            }
            .interactiveDismissDisabled(dirty || action.busy)
            .workspaceAction(action)
            .presenceResource(original.map { "template:\($0.id)" }, action: "editing")
            .task(id: env.session.currentOrgID) {
                await catalog.load(env.api, org: env.session.currentOrgID, allowed: env.session.can(.viewContacts))
                customLoaded = env.session.can(.viewContacts)
            }
            .onAppear { WorkspaceActivity.shared.editorOpened() }
            .onDisappear { WorkspaceActivity.shared.editorClosed() }
        }
    }

    private var preview: WorkspaceDocument {
        guard showSamples else { return draft }
        var values = TemplateVariables.samples
        for key in catalog.custom where values[key] == nil { values[key] = "[\(key)]" }
        return [
            "subject": .string(TemplateVariables.render(subject, values: values, html: false)),
            "body_html": .string(TemplateVariables.render(html, values: values, html: true)),
            "body_plain": .string(TemplateVariables.render(plain, values: values, html: false)),
        ]
    }

    private func variableMenu(_ insert: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(insertions) { item in
                Button(item.label) { insert(item.token) }
            }
        } label: {
            Image(systemName: "curlybraces").accessibilityLabel("Insert a variable")
        }
        .buttonStyle(.borderless)
    }

    private var startersSection: some View {
        Section {
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(TemplateStarter.all) { item in
                        Button {
                            let empty = name.isEmpty && subject.isEmpty && html.isEmpty && plain.isEmpty
                            if empty || starter != nil && !dirtySinceStarter { apply(item) } else { pendingStarter = item }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.tag.uppercased())
                                    .font(.system(size: 10, weight: .semibold)).tracking(0.8)
                                    .foregroundStyle(WTheme.inkTertiary)
                                Text(item.label).font(.system(size: 14, weight: .semibold)).foregroundStyle(WTheme.ink)
                                Text(item.summary).font(.system(size: 12)).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
                            }
                            .frame(width: 150, alignment: .leading)
                            .padding(10)
                            .background(starter == item ? WTheme.accentSoft : WTheme.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(starter == item ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        } header: {
            Text("Start from")
        } footer: {
            Text("Optional. Replace the bracketed parts before saving.")
        }
    }

    /// Whether the draft still matches the starter last picked, so another pick replaces nothing of the member's.
    private var dirtySinceStarter: Bool {
        guard let starter else { return true }
        return name != starter.name || subject != starter.subject || plain != starter.body || !html.isEmpty
    }

    private func apply(_ item: TemplateStarter) {
        starter = item
        name = item.name
        subject = item.subject
        plain = item.body
        html = ""
    }

    private func save() {
        guard valid, !done else { return }
        let org = env.session.currentOrgID
        action.run({
            guard !done else { return }
            let result: EmailTemplate
            if let original {
                let path = "templates/\(original.id)"
                // The API has no precondition, so a newer save by a teammate is checked here first.
                let fresh: EmailTemplate = try await env.api.get(path)
                guard fresh.updatedAt == original.updatedAt else {
                    throw WorkspaceIssue("A teammate changed this template while you were editing. Close the editor to see their version, then make your change again.")
                }
                var body = TemplateWriteBody()
                if trimmedName != original.name { body.name = trimmedName }
                if subject != (original.subject ?? "") { body.subject = subject }
                if html != (original.bodyHTML ?? "") { body.bodyHTML = html }
                if plain != (original.bodyPlain ?? "") { body.bodyPlain = plain }
                result = try await env.api.patch(path, body: body)
            } else {
                let body = TemplateWriteBody(name: trimmedName, subject: subject, bodyHTML: html, bodyPlain: plain)
                result = try await env.api.post("templates", body: body, idempotent: true)
            }
            done = true
            saved(result)
            dismiss()
        }, in: org)
    }
}

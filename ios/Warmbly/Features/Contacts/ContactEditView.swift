import SwiftUI

/// Sparse PATCH /contacts/:id of only the member's changes, merged onto the stored contact, plus confirmed delete; needs Manage contacts.
struct ContactEditSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let categoryStore: ContactCategoryStore
    let onSaved: (Contact) -> Void
    let onDeleted: () -> Void

    /// The contact these edits are measured against; moves forward when a newer stored copy is adopted.
    @State private var base: Contact
    @State private var firstName: String
    @State private var lastName: String
    @State private var email: String
    @State private var company: String
    @State private var phone: String
    @State private var subscribed: Bool
    @State private var selectedCategoryIDs: Set<String>
    @State private var selectedCampaignIDs: Set<String>
    @State private var customFields: [CustomFieldRow]
    @State private var campaignOptions: [ContactMiniCampaign] = []

    @State private var saving = false
    @State private var confirmDelete = false
    @State private var confirmSave = false
    @State private var confirmDiscard = false
    @State private var deleting = false
    @State private var errorMessage: String?
    @State private var notice: String?

    init(
        contact: Contact,
        categoryStore: ContactCategoryStore,
        onSaved: @escaping (Contact) -> Void,
        onDeleted: @escaping () -> Void
    ) {
        self.categoryStore = categoryStore
        self.onSaved = onSaved
        self.onDeleted = onDeleted
        _base = State(initialValue: contact)
        _firstName = State(initialValue: contact.firstName ?? "")
        _lastName = State(initialValue: contact.lastName ?? "")
        _email = State(initialValue: contact.email ?? "")
        _company = State(initialValue: contact.company ?? "")
        _phone = State(initialValue: contact.phone ?? "")
        _subscribed = State(initialValue: contact.subscribed ?? true)
        _selectedCategoryIDs = State(initialValue: Set((contact.categories ?? []).map(\.id)))
        _selectedCampaignIDs = State(initialValue: Set((contact.campaigns ?? []).map(\.id)))
        _customFields = State(initialValue: CustomFieldRow.rows(contact.customFields ?? [:]))
    }

    /// Writes need Manage contacts in a workspace its reseller has not paused; reads stay as they are.
    private var canManage: Bool { ContactAccess.canManage(env.session) }

    // MARK: What changed

    private var baseCategoryIDs: Set<String> { Set((base.categories ?? []).map(\.id)) }
    private var baseCampaignIDs: Set<String> { Set((base.campaigns ?? []).map(\.id)) }
    private var baseFields: [String: String] { base.customFields ?? [:] }
    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// A different mailbox; a change of letter case alone is the same address and is not sent.
    private var emailChanged: Bool { trimmedEmail.lowercased() != (base.email ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var subscribedChanged: Bool { subscribed != (base.subscribed ?? true) }
    private var resubscribing: Bool { subscribedChanged && subscribed }
    private var removedCampaigns: [ContactMiniCampaign] {
        (base.campaigns ?? []).filter { !selectedCampaignIDs.contains($0.id) }
    }

    /// Custom fields as typed: changed or added keys, and keys the member deleted.
    private var fieldEdits: (set: [String: String], removed: Set<String>) {
        var set: [String: String] = [:]
        var kept = Set<String>()
        for row in customFields {
            guard let key = row.effectiveKey else { continue }
            kept.insert(key)
            if baseFields[key] != row.value { set[key] = row.value }
        }
        return (set, Set(baseFields.keys).subtracting(kept))
    }

    private var fieldsChanged: Bool {
        let edits = fieldEdits
        return !edits.set.isEmpty || !edits.removed.isEmpty
    }

    /// Duplicate, nameless or invalid field names are refused rather than silently dropped.
    private var fieldProblem: String? {
        var seen = Set<String>()
        for row in customFields {
            let name = ContactFieldName.normalized(row.key)
            if name.isEmpty {
                if !row.value.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "A custom field with a value needs a name.") }
                continue
            }
            let key = row.effectiveKey ?? name
            guard seen.insert(key.lowercased()).inserted else { return String(localized: "“\(name)” is listed twice. Keep one of them.") }
            if key != row.originalKey, let problem = ContactFieldName.problem(name) { return problem }
        }
        return nil
    }

    private var emailProblem: String? {
        guard emailChanged else { return nil }
        if trimmedEmail.isEmpty { return String(localized: "A contact's email can be changed but not removed.") }
        let parts = trimmedEmail.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasSuffix(".") else {
            return String(localized: "That doesn't look like an email address.")
        }
        return nil
    }

    private var isDirty: Bool {
        firstName != (base.firstName ?? "")
            || lastName != (base.lastName ?? "")
            || emailChanged
            || company != (base.company ?? "")
            || phone != (base.phone ?? "")
            || subscribedChanged
            || selectedCategoryIDs != baseCategoryIDs
            || selectedCampaignIDs != baseCampaignIDs
            || fieldsChanged
    }

    /// Changes that are hard to undo, confirmed together before anything is sent.
    private var weightyChanges: [String] {
        var out: [String] = []
        if emailChanged, emailProblem == nil {
            out.append(String(localized: "The address becomes \(trimmedEmail). Its verification verdict and the delivery evidence from the old address are cleared, and it is checked again."))
        }
        if resubscribing {
            out.append(String(localized: "They are marked subscribed, so campaigns can email them again. Only do this if they asked to hear from you."))
        }
        if !removedCampaigns.isEmpty {
            let names = removedCampaigns.map { $0.name ?? String(localized: "Campaign") }.joined(separator: ", ")
            out.append(String(localized: "They leave \(names), and anything still scheduled for them there stops."))
        }
        return out
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("First name", text: $firstName)
                        .textContentType(.givenName)
                    TextField("Last name", text: $lastName)
                        .textContentType(.familyName)
                }
                Section {
                    TextField("Email", text: $email)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Company", text: $company)
                    TextField("Phone", text: $phone)
                        .keyboardType(.phonePad)
                    Toggle("Subscribed", isOn: $subscribed)
                } header: {
                    Text("Details")
                } footer: {
                    if let emailProblem {
                        Text(emailProblem).foregroundStyle(WTheme.negative)
                    } else if emailChanged {
                        Text("Changing the address clears its verification and delivery evidence. You'll confirm before it's saved.")
                    } else if subscribed != (base.subscribed ?? true), !subscribed {
                        Text("Unsubscribed contacts are skipped by every campaign.")
                    }
                }
                .disabled(!canManage)
                campaignsSection
                customFieldsSection
                categorySection
                if let notice {
                    Section { Label(notice, systemImage: "arrow.triangle.2.circlepath").foregroundStyle(WTheme.warning) }
                }
            }
            .contactFormChrome()
            .navigationTitle("Edit contact")
            .navigationBarTitleDisplayMode(.inline)
            .task { await loadCampaignOptions() }
            .presenceEditingWhileVisible(base.id)
            .interactiveDismissDisabled(isDirty || saving || deleting)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if isDirty { confirmDiscard = true } else { dismiss() } }
                        .disabled(saving || deleting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Save") { requestSave() }
                            .fontWeight(.semibold)
                            .disabled(!canManage || !isDirty || deleting || emailProblem != nil || fieldProblem != nil)
                    }
                }
            }
            .task { if categoryStore.categories.isEmpty { await categoryStore.load(env.api) } }
            .onChange(of: canManage) { _, allowed in if !allowed { confirmSave = false; confirmDelete = false } }
            .confirmationDialog("Save these changes?", isPresented: $confirmSave, titleVisibility: .visible) {
                Button("Save changes") { Task { await save() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(weightyChanges.joined(separator: "\n\n"))
            }
            .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
            .confirmationDialog(
                "Delete contact?",
                isPresented: $confirmDelete,
                titleVisibility: .visible
            ) {
                Button("Delete \(base.displayName)", role: .destructive) {
                    Task { await delete() }
                }
            } message: {
                Text("This removes the contact from your workspace. This can't be undone.")
            }
            .alert("Couldn't save", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var campaignsSection: some View {
        Section {
            if campaignOptions.isEmpty {
                Text("No campaigns yet.")
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
            } else {
                ForEach(campaignOptions) { campaign in
                    Button {
                        toggleCampaign(campaign.id)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "paperplane")
                                .font(.system(size: 13))
                                .foregroundStyle(WTheme.inkSecondary)
                                .frame(width: 16)
                            Text(campaign.name ?? "Campaign")
                                .foregroundStyle(WTheme.ink)
                                .lineLimit(1)
                            Spacer()
                            ContactCheckCircle(on: selectedCampaignIDs.contains(campaign.id), size: 20)
                        }
                    }
                    .disabled(!canManage)
                }
            }
        } header: {
            Text("Campaigns")
        } footer: {
            Text("Add this contact as a lead, or remove them from a campaign.")
        }
    }

    @ViewBuilder
    private var customFieldsSection: some View {
        Section {
            ForEach($customFields) { $row in
                HStack(spacing: 8) {
                    TextField("Field", text: $row.key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(maxWidth: 130, alignment: .leading)
                    Divider()
                    TextField("Value", text: $row.value)
                }
                .disabled(!canManage)
            }
            .onDelete { if canManage { customFields.remove(atOffsets: $0) } }
            if canManage {
                Button {
                    customFields.append(CustomFieldRow(key: "", value: ""))
                } label: {
                    Label("Add custom field", systemImage: "plus")
                }
            }
        } header: {
            Text("Custom fields")
        } footer: {
            if let fieldProblem { Text(fieldProblem).foregroundStyle(WTheme.negative) }
        }
    }

    @ViewBuilder
    private var categorySection: some View {
        Section {
            if categoryStore.categories.isEmpty {
                Text(canManage ? "No categories in this workspace yet." : "No categories in this workspace yet. A teammate who manages contacts can create them.")
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
            } else {
                ForEach(categoryStore.categories) { category in
                    Button {
                        toggle(category.id)
                    } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(ContactColor.dot(category.color, seed: category.id))
                                .frame(width: 9, height: 9)
                                .frame(width: 16)
                            Text(category.title ?? "Untitled")
                                .foregroundStyle(WTheme.ink)
                            Spacer()
                            ContactCheckCircle(on: selectedCategoryIDs.contains(category.id), size: 20)
                        }
                    }
                    .disabled(!canManage)
                }
            }
            if canManage {
                // Your picks here stay as they are while you add or rename categories.
                NavigationLink {
                    ContactLabelsView()
                        .onDisappear { Task { await categoryStore.load(env.api) } }
                } label: {
                    Label(categoryStore.categories.isEmpty ? "Create a category" : "Manage categories", systemImage: "tag")
                }
            }
        } header: {
            Text("Categories")
        }
        if canManage {
            Section {
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    if deleting {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Delete contact", systemImage: "trash")
                    }
                }
                .disabled(deleting || saving)
            }
        }
    }

    private func toggle(_ id: String) {
        if selectedCategoryIDs.contains(id) {
            selectedCategoryIDs.remove(id)
        } else {
            selectedCategoryIDs.insert(id)
        }
    }

    private func toggleCampaign(_ id: String) {
        if selectedCampaignIDs.contains(id) {
            selectedCampaignIDs.remove(id)
        } else {
            selectedCampaignIDs.insert(id)
        }
    }

    private func loadCampaignOptions() async {
        guard campaignOptions.isEmpty else { return }
        if let all = await ContactCampaignOptions.loadAll(env.api) { campaignOptions = all }
    }

    // MARK: Save

    private func requestSave() {
        guard canManage, isDirty, emailProblem == nil, fieldProblem == nil else { return }
        if weightyChanges.isEmpty { Task { await save() } } else { confirmSave = true }
    }

    private func save() async {
        guard canManage, !saving, isDirty, emailProblem == nil, fieldProblem == nil else { return }
        saving = true
        notice = nil
        defer { saving = false }
        let id = base.id
        do {
            guard let scope = await UniboxActionScope.current(env) else { throw RequestScopeError.workspaceChanged }
            let stored: Contact = try await scope.run { try await env.api.get("contacts/\(id)") }
            guard await scope.isCurrent(env), stored.id == id else { throw RequestScopeError.workspaceChanged }
            if let conflict = adopt(stored) {
                notice = conflict
                onSaved(stored)
                return
            }
            guard ContactAccess.canManage(env.session) else {
                throw WorkspaceIssue(String(localized: "Your role or this workspace's status no longer allows changing contacts."))
            }
            let body = patch(onto: stored)
            let patched: Contact = try await scope.run { try await env.api.patch("contacts/\(id)", body: body) }
            guard await scope.isCurrent(env) else { throw RequestScopeError.workspaceChanged }
            // The detail read carries what the server reset (a changed address loses its verdict and evidence).
            var result = patched
            if let fresh: Contact = try? await scope.run({ try await env.api.get("contacts/\(id)") }),
               await scope.isCurrent(env), fresh.id == id {
                result = fresh
            } else if body.email != nil {
                result.verificationDetail = nil
            }
            onSaved(result)
            dismiss()
        } catch {
            guard !ContactAccess.isAbandoned(error) else { return }
            env.session.notePartnerRefusal((error as? APIError)?.code, in: env.session.workspaceOwner?.orgID)
            errorMessage = error.localizedDescription
        }
    }

    /// Rebases onto the stored contact; a field both sides changed is a conflict that keeps the member's value.
    private func adopt(_ stored: Contact) -> String? {
        var conflicts: [String] = []
        func scalar(_ name: String, _ value: inout String, _ old: String?, _ new: String?) {
            let old = old ?? "", new = new ?? ""
            if value == old { value = new } else if old != new, value != new { conflicts.append(name) }
        }
        scalar(String(localized: "first name"), &firstName, base.firstName, stored.firstName)
        scalar(String(localized: "last name"), &lastName, base.lastName, stored.lastName)
        scalar(String(localized: "company"), &company, base.company, stored.company)
        scalar(String(localized: "phone"), &phone, base.phone, stored.phone)
        if !emailChanged {
            email = stored.email ?? ""
        } else if (base.email ?? "").lowercased() != (stored.email ?? "").lowercased(),
                  trimmedEmail.lowercased() != (stored.email ?? "").lowercased() {
            conflicts.append(String(localized: "email"))
        }
        let oldSub = base.subscribed ?? true, newSub = stored.subscribed ?? true
        if subscribed == oldSub { subscribed = newSub } else if oldSub != newSub, subscribed != newSub { conflicts.append(String(localized: "subscription")) }
        // Field rows the member left alone take the stored value; edited ones are checked key by key.
        let oldFields = baseFields, newFields = stored.customFields ?? [:]
        let edits = fieldEdits
        for key in Set(edits.set.keys).union(edits.removed) where oldFields[key] != newFields[key] {
            if edits.removed.contains(key) ? newFields[key] != nil : newFields[key] != edits.set[key] {
                conflicts.append(String(localized: "the “\(key)” field"))
            }
        }
        var rows = customFields.filter { row in
            guard let key = row.effectiveKey else { return true }
            return edits.set[key] != nil || newFields[key] != nil
        }
        for index in rows.indices {
            if let key = rows[index].effectiveKey, edits.set[key] == nil, let value = newFields[key] { rows[index].value = value }
        }
        let listed = Set(rows.compactMap(\.effectiveKey))
        for (key, value) in newFields.sorted(by: { $0.key < $1.key }) where oldFields[key] == nil && !listed.contains(key) {
            rows.append(CustomFieldRow(key: key, value: value, originalKey: key))
        }
        customFields = rows
        // Memberships merge as differences, so the member's picks keep their meaning on the new set.
        let addedCats = selectedCategoryIDs.subtracting(baseCategoryIDs), removedCats = baseCategoryIDs.subtracting(selectedCategoryIDs)
        selectedCategoryIDs = Set((stored.categories ?? []).map(\.id)).union(addedCats).subtracting(removedCats)
        let addedCamps = selectedCampaignIDs.subtracting(baseCampaignIDs), removedCamps = baseCampaignIDs.subtracting(selectedCampaignIDs)
        selectedCampaignIDs = Set((stored.campaigns ?? []).map(\.id)).union(addedCamps).subtracting(removedCamps)
        base = stored
        guard !conflicts.isEmpty else { return nil }
        return String(localized: "Someone else changed the \(conflicts.joined(separator: ", ")) while you were editing. Your version is kept here; check it against theirs and save again.")
    }

    /// Only what the member changed; memberships and fields are applied as differences onto the stored contact.
    private func patch(onto stored: Contact) -> ContactUpdateBody {
        var body = ContactUpdateBody()
        if firstName != (base.firstName ?? "") { body.firstName = firstName }
        if lastName != (base.lastName ?? "") { body.lastName = lastName }
        if emailChanged { body.email = trimmedEmail }
        if company != (base.company ?? "") { body.company = company }
        if phone != (base.phone ?? "") { body.phone = phone }
        if subscribedChanged { body.subscribed = subscribed }
        let addedCats = selectedCategoryIDs.subtracting(baseCategoryIDs), removedCats = baseCategoryIDs.subtracting(selectedCategoryIDs)
        if !addedCats.isEmpty || !removedCats.isEmpty {
            body.addCategories = addedCats.sorted()
            body.removeCategories = removedCats.sorted()
        }
        if selectedCampaignIDs != baseCampaignIDs {
            let added = selectedCampaignIDs.subtracting(baseCampaignIDs), removed = baseCampaignIDs.subtracting(selectedCampaignIDs)
            body.campaigns = Set((stored.campaigns ?? []).map(\.id)).union(added).subtracting(removed).sorted()
        }
        let edits = fieldEdits
        if !edits.set.isEmpty || !edits.removed.isEmpty {
            var merged = stored.customFields ?? [:]
            for key in edits.removed { merged.removeValue(forKey: key) }
            for (key, value) in edits.set { merged[key] = value }
            body.customFields = merged
        }
        return body
    }

    // MARK: Delete

    private func delete() async {
        guard canManage, !deleting else { return }
        deleting = true
        defer { deleting = false }
        let id = base.id
        do {
            guard let scope = await UniboxActionScope.current(env) else { throw RequestScopeError.workspaceChanged }
            guard ContactAccess.canManage(env.session) else {
                throw WorkspaceIssue(String(localized: "Your role or this workspace's status no longer allows deleting contacts."))
            }
            do {
                let _: EmptyBody = try await scope.run { try await env.api.delete("contacts/\(id)") }
            } catch let APIError.server(status, _) where status == 404 {
                // Already gone, which is what was asked for.
            }
            guard await scope.isCurrent(env) else { throw RequestScopeError.workspaceChanged }
            onDeleted()
            dismiss()
        } catch {
            guard !ContactAccess.isAbandoned(error) else { return }
            env.session.notePartnerRefusal((error as? APIError)?.code, in: env.session.workspaceOwner?.orgID)
            errorMessage = error.localizedDescription
        }
    }
}

/// One editable custom-field key/value row in the contact edit form.
struct CustomFieldRow: Identifiable, Hashable {
    let id = UUID()
    var key: String
    var value: String
    /// The stored key this row was loaded with, kept verbatim while the member leaves it alone.
    var originalKey: String? = nil

    /// The key this row writes: the stored one when untouched, otherwise the normalized name; nil when blank.
    var effectiveKey: String? {
        if let originalKey, key == originalKey { return originalKey }
        let name = ContactFieldName.normalized(key)
        return name.isEmpty ? nil : name
    }

    static func rows(_ fields: [String: String]) -> [CustomFieldRow] {
        fields.sorted { $0.key < $1.key }.map { CustomFieldRow(key: $0.key, value: $0.value, originalKey: $0.key) }
    }
}

// MARK: - Presence helper

/// Claims the contact as "editing" while an edit form is visible; the detail's own claim resumes after.
private struct PresenceEditingModifier: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    let id: String

    func body(content: Content) -> some View {
        content.presenceResource("contact:\(id)", action: "editing")
    }
}

extension View {
    func presenceEditingWhileVisible(_ id: String) -> some View {
        modifier(PresenceEditingModifier(id: id))
    }

    /// Grouped form on the app's subtle band instead of the system grey.
    func contactFormChrome() -> some View {
        scrollContentBackground(.hidden)
            .background(WTheme.surface)
    }
}

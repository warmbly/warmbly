import SwiftUI

/// The Salesforce settings document; the server replaces it whole on save, so edits keep unknown keys.
@MainActor @Observable
final class SalesforceSettingsModel {
    private(set) var saved: WorkspaceDocument = [:]
    var draft: WorkspaceDocument = [:]
    private(set) var defaults: WorkspaceDocument = [:]
    private(set) var warmblyFields: [WorkspaceDocument] = []
    private(set) var metadata: WorkspaceDocument = [:]
    private(set) var metadataIssue: String?
    private(set) var customKeys: [String] = []
    private(set) var issue: String?
    private(set) var loaded = false

    var dirty: Bool { loaded && draft != saved }

    func load(_ api: APIClient, base: String) async {
        issue = nil
        do {
            let answer: WorkspaceValue = try await api.get("\(base)/settings")
            try Task.checkCancellation()
            let root = answer.record
            saved = root.object("settings")
            if !loaded || draft.isEmpty { draft = saved }
            defaults = root.object("defaults")
            warmblyFields = root.rows("warmbly_fields")
            loaded = true
        } catch is CancellationError {
            return
        } catch {
            issue = error.localizedDescription
        }
        // Metadata and custom keys only feed pickers; a failure leaves typed entry available.
        do {
            let meta: WorkspaceValue = try await api.get("\(base)/metadata")
            metadata = meta.record
            metadataIssue = nil
        } catch {
            metadataIssue = error.localizedDescription
        }
        if let keys: WorkspaceValue = try? await api.get("contacts/custom-fields") {
            customKeys = keys.record.strings("data")
        }
    }

    /// Settings someone else saved after these were loaded; set when a save stopped to ask.
    private(set) var newer: WorkspaceDocument?

    /// The server has no version check, so a save rereads first and stops if a teammate changed it.
    func save(_ api: APIClient, base: String, overwrite: Bool = false) async throws {
        if !overwrite {
            let current: WorkspaceValue = try await api.get("\(base)/settings")
            let stored = current.record.object("settings")
            if stored != saved {
                newer = stored
                return
            }
        }
        newer = nil
        let answer = try await api.change(.put, "\(base)/settings", draft)
        let stored = answer.record.object("settings")
        saved = stored.isEmpty ? draft : stored
        draft = saved
    }

    func discard() { draft = saved }

    /// Takes the newer saved settings and drops these edits.
    func adoptNewer() {
        guard let newer else { return }
        saved = newer
        draft = newer
        self.newer = nil
    }

    func keepEditing() { newer = nil }

    func picklist(_ key: String) -> [(String, String)] {
        metadata.rows(key).map { ($0.text("value"), $0.text("label", $0.text("value"))) }
    }

    func fields(_ object: String) -> [WorkspaceDocument] {
        metadata.rows(object == "Contact" ? "contact_fields" : "lead_fields")
    }
}

/// Holds back navigation while edits are unsaved, and asks before throwing them away.
private struct SalesforceDirtyGuard: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    let model: SalesforceSettingsModel
    @State private var asking = false

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(model.dirty)
            .toolbar {
                if model.dirty {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Discard") { asking = true }
                    }
                }
            }
            .confirmationDialog("Discard your unsaved Salesforce settings?", isPresented: $asking, titleVisibility: .visible) {
                Button("Discard changes", role: .destructive) {
                    model.discard()
                    dismiss()
                }
                Button("Keep editing", role: .cancel) {}
            }
    }
}

/// Shared shell: loads the document, shows a save button, and reports failures.
private struct SalesforceSettingsShell<Content: View>: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let base: String
    let model: SalesforceSettingsModel
    let content: () -> Content
    @State private var action = WorkspaceAction()

    init(title: String, base: String, model: SalesforceSettingsModel, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.base = base
        self.model = model
        self.content = content
    }

    var body: some View {
        Group {
            if model.loaded {
                Form { content() }
                    .scrollDismissesKeyboard(.interactively)
            } else if let issue = model.issue {
                ContentUnavailableView {
                    Label("Couldn't load settings", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(issue)
                } actions: {
                    Button("Try again") { Task { await model.load(env.api, base: base) } }
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if IntegrationAccess.canWrite(env.session) && model.loaded {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(overwrite: false) }
                        .disabled(!model.dirty || action.busy)
                }
            }
        }
        .confirmationDialog("These settings changed since you opened them.", isPresented: Binding(
            get: { model.newer != nil && !action.busy }, set: { if !$0 { model.keepEditing() } }
        ), titleVisibility: .visible) {
            Button("Save mine over theirs", role: .destructive) { save(overwrite: true) }
            Button("Load the newer settings") { model.adoptNewer() }
            Button("Keep editing", role: .cancel) { model.keepEditing() }
        } message: {
            Text("Someone saved Salesforce settings after you loaded them. Saving yours replaces their changes.")
        }
        .modifier(SalesforceDirtyGuard(model: model))
        .workspaceAction(action)
        .task { if !model.loaded { await model.load(env.api, base: base) } }
    }

    private func save(overwrite: Bool) {
        action.run({
            try await model.save(env.api, base: base, overwrite: overwrite)
            if model.newer == nil { action.notice = "Salesforce settings saved." }
        }, in: env.session.currentOrgID)
    }
}

private extension Binding where Value == WorkspaceDocument {
    /// A value two levels down, such as `matching.owner`.
    func nested(_ group: String, _ key: String) -> Binding<String> {
        Binding<String>(get: { wrappedValue.object(group).text(key) },
                        set: { var g = wrappedValue.object(group); g[key] = .string($0); wrappedValue[group] = .object(g) })
    }

    func nestedFlag(_ group: String, _ key: String) -> Binding<Bool> {
        Binding<Bool>(get: { wrappedValue.object(group).flag(key) },
                      set: { var g = wrappedValue.object(group); g[key] = .bool($0); wrappedValue[group] = .object(g) })
    }

    func nestedStrings(_ group: String, _ key: String) -> Binding<[String]> {
        Binding<[String]>(get: { wrappedValue.object(group).strings(key) },
                          set: { var g = wrappedValue.object(group); g[key] = .strings($0); wrappedValue[group] = .object(g) })
    }
}

// MARK: - Sync rules

struct SalesforceRulesView: View {
    @Environment(AppEnvironment.self) private var env
    let base: String
    @State private var model = SalesforceSettingsModel()
    @State private var resetting = false
    @State private var ownerNames: [String: String] = [:]

    private var write: Bool { IntegrationAccess.canWrite(env.session) }

    static let activityKinds: [(String, String)] = [
        ("sent", "Email sent"), ("replied", "Reply"), ("meeting_booked", "Meeting booked"),
        ("bounced", "Bounced"), ("unsubscribed", "Unsubscribed"), ("opened", "Opened"), ("clicked", "Clicked")
    ]

    static let replyIntents: [(String, String)] = [
        ("any", "Any reply"), ("positive", "Positive"), ("question", "Question"),
        ("neutral", "Neutral"), ("negative", "Negative"), ("out_of_office", "Out of office")
    ]

    var body: some View {
        SalesforceSettingsShell(title: "Sync rules", base: base, model: model) {
            Group {
                Section {
                    Toggle("Sync with Salesforce", isOn: $model.draft.flag("enabled"))
                } footer: {
                    Text("The master switch for activity logging, status writeback and reading changes from Salesforce. Imports and the contact panel work either way.")
                }
                matching
                activity
                writeback
                inbound
                Section {
                    LabeledContent("Daily API budget") {
                        TextField("Default", value: Binding<Int?>(
                            get: { let n = model.draft.int("daily_api_budget"); return n == 0 ? nil : n },
                            set: { model.draft["daily_api_budget"] = .integer(max(0, $0 ?? 0)) }
                        ), format: .number.grouping(.never))
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text("API usage")
                } footer: {
                    Text("The most calls Warmbly makes a day. Leave empty to use a fifth of your org's daily allocation.")
                }
                if write && !model.defaults.isEmpty {
                    Section {
                        Button("Reset sync rules to defaults", systemImage: "arrow.counterclockwise") { resetting = true }
                    } footer: {
                        Text("Field mapping is kept. Nothing changes until you save.")
                    }
                }
            }
            .disabled(!write)
        }
        .confirmationDialog("Reset the sync rules to their defaults? Nothing changes until you save.", isPresented: $resetting, titleVisibility: .visible) {
            Button("Reset", role: .destructive) {
                var next = model.defaults
                next["field_map"] = model.draft["field_map"]
                next["enabled"] = model.draft["enabled"]
                for (key, value) in model.draft where next[key] == nil { next[key] = value }
                model.draft = next
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: Matching

    @ViewBuilder private var matching: some View {
        Section {
            Picker("When an email is both", selection: $model.draft.nested("matching", "prefer")) {
                Text("Use the Contact").tag("contact")
                Text("Use the Lead").tag("lead")
            }
            Picker("Create a missing person", selection: $model.draft.nested("matching", "create_when")) {
                Text("Never").tag("never")
                Text("On a reply or meeting").tag("reply")
                Text("On the first email").tag("send")
            }
            if model.draft.object("matching").text("create_when") != "never" {
                Picker("Create as", selection: $model.draft.nested("matching", "create_as")) {
                    Text("Lead").tag("lead")
                    Text("Contact").tag("contact")
                }
                picklist("Lead source", key: "lead_sources", binding: $model.draft.nested("matching", "lead_source"))
                picklist("Lead status", key: "lead_statuses", binding: $model.draft.nested("matching", "lead_status"))
                Picker("Owner", selection: $model.draft.nested("matching", "owner")) {
                    Text("The connected user").tag("connected_user")
                    Text("The sender").tag("sender")
                    Text("A chosen user").tag("fixed")
                }
                if model.draft.object("matching").text("owner") == "fixed" {
                    NavigationLink {
                        WorkspacePicker(title: "Record owner", source: ownerSource, multiple: false,
                                        selected: $model.draft.singleNested("matching", "owner_id"), names: $ownerNames)
                    } label: {
                        let owner = model.draft.object("matching").text("owner_id")
                        LabeledContent("Salesforce user", value: owner.isEmpty ? "Choose" : (ownerNames[owner] ?? owner))
                    }
                }
                Toggle("Run lead assignment rules", isOn: $model.draft.nestedFlag("matching", "run_assignment_rules"))
            }
        } header: {
            Text("Matching")
        } footer: {
            Text("Email address matches records. The sender is the Salesforce user with the sending mailbox's address.")
        }
    }

    private var ownerSource: WorkspaceSource {
        WorkspaceSource(query: .init("\(base)/users"), searchParam: "q")
    }

    // MARK: Activity

    @ViewBuilder private var activity: some View {
        Section {
            ForEach(Self.activityKinds, id: \.0) { key, label in
                Toggle(label, isOn: $model.draft.nestedFlag("activity", key))
            }
            Toggle("Include the email text", isOn: $model.draft.nestedFlag("activity", "include_body"))
            Picker("Assign tasks to", selection: $model.draft.nested("activity", "assign_to")) {
                Text("The record owner").tag("record_owner")
                Text("The sender").tag("sender")
                Text("The connected user").tag("connected_user")
            }
            Toggle("Relate to the open opportunity", isOn: $model.draft.nestedFlag("activity", "relate_to_opportunity"))
        } header: {
            Text("Log as Salesforce tasks")
        } footer: {
            Text("A Contact's tasks go on their account's open opportunity when there is one, else the account.")
        }
    }

    // MARK: Writeback

    @ViewBuilder private var writeback: some View {
        Section {
            picklist("When first emailed", key: "lead_statuses", binding: $model.draft.nested("writeback", "lead_status_on_sent"))
            ForEach(Self.replyIntents, id: \.0) { intent, label in
                picklist("Reply: \(label)", key: "lead_statuses", binding: replyStatus(intent))
            }
            picklist("When a meeting is booked", key: "lead_statuses", binding: $model.draft.nested("writeback", "lead_status_on_meeting"))
            Toggle("Never move a Lead backwards", isOn: $model.draft.nestedFlag("writeback", "never_move_backwards"))
        } header: {
            Text("Lead status")
        } footer: {
            Text("Leave a status empty to leave Leads alone at that step. Never moving backwards keeps a Lead that is further along the status list where it is.")
        }
    }

    private func replyStatus(_ intent: String) -> Binding<String> {
        Binding(get: { model.draft.object("writeback").object("lead_status_on_reply").text(intent) },
                set: { value in
                    var wb = model.draft.object("writeback")
                    var map = wb.object("lead_status_on_reply")
                    if value.isEmpty { map.removeValue(forKey: intent) } else { map[intent] = .string(value) }
                    wb["lead_status_on_reply"] = .object(map)
                    model.draft["writeback"] = .object(wb)
                })
    }

    // MARK: Inbound

    @ViewBuilder private var inbound: some View {
        Section {
            Picker("Email opt-out", selection: $model.draft.nested("inbound", "opt_out")) {
                Text("Both ways").tag("both")
                Text("Warmbly to Salesforce").tag("to_salesforce")
                Text("Salesforce to Warmbly").tag("from_salesforce")
                Text("Off").tag("off")
            }
            Toggle("Pause converted Leads", isOn: $model.draft.nestedFlag("inbound", "pause_on_converted"))
            let statuses = model.picklist("lead_statuses")
            if statuses.isEmpty {
                WorkspaceStringList(title: "Pause at Lead statuses", values: $model.draft.nestedStrings("inbound", "pause_on_statuses"))
            } else {
                WorkspaceChecks(title: "Pause at Lead statuses", options: statuses, selected: $model.draft.nestedStrings("inbound", "pause_on_statuses"))
            }
            Toggle("Pause Contacts with an open opportunity", isOn: $model.draft.nestedFlag("inbound", "pause_on_open_opportunity"))
        } header: {
            Text("Changes in Salesforce")
        } footer: {
            Text("Paused people stop receiving campaign steps. Up to 50 statuses.")
        }
    }

    /// A picklist from the org's metadata, falling back to typed text when it could not be read.
    @ViewBuilder private func picklist(_ title: String, key: String, binding: Binding<String>) -> some View {
        let values = model.picklist(key)
        if values.isEmpty {
            LabeledContent(title) {
                TextField("Not set", text: binding).multilineTextAlignment(.trailing)
            }
        } else {
            Picker(title, selection: binding) {
                Text("Not set").tag("")
                if !binding.wrappedValue.isEmpty && !values.contains(where: { $0.0 == binding.wrappedValue }) {
                    Text(binding.wrappedValue).tag(binding.wrappedValue)
                }
                ForEach(values, id: \.0) { value, label in Text(label).tag(value) }
            }
        }
    }
}

private extension Binding where Value == WorkspaceDocument {
    func singleNested(_ group: String, _ key: String) -> Binding<[String]> {
        Binding<[String]>(get: { let v = wrappedValue.object(group).text(key); return v.isEmpty ? [] : [v] },
                          set: { var g = wrappedValue.object(group); g[key] = $0.first.map(WorkspaceValue.string) ?? .null; wrappedValue[group] = .object(g) })
    }
}

// MARK: - Field mapping

struct SalesforceFieldMappingView: View {
    @Environment(AppEnvironment.self) private var env
    let base: String
    @State private var model = SalesforceSettingsModel()
    @State private var object = "Lead"
    @State private var editing: SalesforceRuleDraft?
    @State private var resetting = false

    private var write: Bool { IntegrationAccess.canWrite(env.session) }
    private var rules: [WorkspaceDocument] { model.draft.rows("field_map") }

    var body: some View {
        SalesforceSettingsShell(title: "Field mapping", base: base, model: model) {
            Section {
                Picker("Object", selection: $object) {
                    Text("Lead · \(rules.filter { $0.text("object") == "Lead" }.count)").tag("Lead")
                    Text("Contact · \(rules.filter { $0.text("object") == "Contact" }.count)").tag("Contact")
                }
                .pickerStyle(.segmented)
                if let issue = model.metadataIssue {
                    Label("Salesforce fields couldn't be read, so names are typed by hand. \(issue)", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            } footer: {
                Text("Email always matches records. These rules move everything else.")
            }
            Section {
                let shown = rules.enumerated().filter { $0.element.text("object") == object }
                if shown.isEmpty {
                    Text("No \(object) fields are mapped.").foregroundStyle(.secondary)
                }
                ForEach(shown, id: \.offset) { index, rule in
                    Button {
                        editing = SalesforceRuleDraft(index: index, rule: rule)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(warmblyLabel(rule.text("warmbly"))) \(Self.arrow(rule.text("direction"))) \(salesforceLabel(rule.text("salesforce")))")
                                .foregroundStyle(WTheme.ink)
                            Text("\(Self.directionName(rule.text("direction"))) · \(Self.policyName(rule.text("policy")))")
                                .font(.caption).foregroundStyle(duplicate(rule) ? WTheme.negative : .secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(!write)
                    .swipeActions {
                        if write {
                            Button("Remove", systemImage: "trash", role: .destructive) { remove(index) }
                        }
                    }
                }
                if write {
                    Button("Add field", systemImage: "plus") {
                        editing = SalesforceRuleDraft(index: nil, rule: [
                            "object": .string(object), "warmbly": .string(""), "salesforce": .string(""),
                            "direction": .string("push"), "policy": .string("if_empty")
                        ])
                    }
                    .disabled(rules.count >= 100)
                }
            } footer: {
                Text("Engagement fields only push. Related fields such as Account.Name can only be read. Two-way fields resolve conflicts with the policy; Only fill blanks never overwrites a value on either side. Up to 100 rules.")
            }
            if write && !model.defaults.rows("field_map").isEmpty {
                Section {
                    Button("Reset to defaults", systemImage: "arrow.counterclockwise") { resetting = true }
                }
            }
        }
        .sheet(item: $editing) { draft in
            NavigationStack {
                SalesforceRuleEditor(model: model, draft: draft) { updated in
                    var list = rules
                    if let index = draft.index, list.indices.contains(index) { list[index] = updated } else { list.append(updated) }
                    model.draft["field_map"] = .records(list)
                }
            }
        }
        .confirmationDialog("Replace every field rule, for Leads and Contacts, with the defaults? Nothing changes until you save.",
                            isPresented: $resetting, titleVisibility: .visible) {
            Button("Reset", role: .destructive) { model.draft["field_map"] = model.defaults["field_map"] ?? .array([]) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func remove(_ index: Int) {
        var list = rules
        guard list.indices.contains(index) else { return }
        list.remove(at: index)
        model.draft["field_map"] = .records(list)
    }

    private func duplicate(_ rule: WorkspaceDocument) -> Bool {
        let key = Self.ruleKey(rule)
        return rules.filter { Self.ruleKey($0) == key }.count > 1
    }

    static func ruleKey(_ r: WorkspaceDocument) -> String {
        r.text("object") + "|" + r.text("salesforce").lowercased() + "|" + r.text("direction")
    }

    private func warmblyLabel(_ key: String) -> String {
        if key.hasPrefix("custom:") { return "Custom: " + key.dropFirst("custom:".count) }
        return model.warmblyFields.first { $0.text("key") == key }?.text("label", key) ?? (key.isEmpty ? "Choose" : key)
    }

    private func salesforceLabel(_ name: String) -> String {
        model.fields(object).first { $0.text("name") == name }?.text("label", name) ?? (name.isEmpty ? "Choose" : name)
    }

    static func arrow(_ direction: String) -> String {
        switch direction {
        case "pull": "←"
        case "both": "↔"
        default: "→"
        }
    }

    static func directionName(_ direction: String) -> String {
        switch direction {
        case "pull": "Salesforce to Warmbly"
        case "both": "Two-way"
        default: "Warmbly to Salesforce"
        }
    }

    static func policyName(_ policy: String) -> String {
        policy == "overwrite" ? "Always overwrite" : "Only fill blanks"
    }
}

struct SalesforceRuleDraft: Identifiable {
    let id = UUID()
    let index: Int?
    let rule: WorkspaceDocument
}

private struct SalesforceRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    let model: SalesforceSettingsModel
    let draft: SalesforceRuleDraft
    let save: (WorkspaceDocument) -> Void
    @State private var rule: WorkspaceDocument
    @State private var customKey = ""

    init(model: SalesforceSettingsModel, draft: SalesforceRuleDraft, save: @escaping (WorkspaceDocument) -> Void) {
        self.model = model
        self.draft = draft
        self.save = save
        _rule = State(initialValue: draft.rule)
        let w = draft.rule.text("warmbly")
        _customKey = State(initialValue: w.hasPrefix("custom:") ? String(w.dropFirst("custom:".count)) : "")
    }

    private var object: String { rule.text("object", "Lead") }
    private var warmbly: String { rule.text("warmbly") }
    private var salesforce: String { rule.text("salesforce") }
    private var field: WorkspaceDocument? { model.fields(object).first { $0.text("name") == salesforce } }

    private var allowed: [String] {
        if warmbly.hasPrefix("engagement.") { return ["push"] }
        if salesforce.contains(".") { return ["pull"] }
        if let field, !field.flag("updateable", true) || field.flag("calculated") { return ["pull"] }
        return ["push", "pull", "both"]
    }

    private var valid: Bool {
        let w = warmbly == "custom:" ? "" : warmbly
        return !w.isEmpty && !salesforce.trimmedField.isEmpty && allowed.contains(rule.text("direction"))
    }

    var body: some View {
        Form {
            Section("Warmbly field") {
                Picker("Field", selection: Binding(get: { warmbly.hasPrefix("custom:") ? "custom:" : warmbly }, set: { value in
                    rule["warmbly"] = .string(value == "custom:" ? "custom:" + customKey.trimmedField : value)
                    normalize()
                })) {
                    Text("Choose").tag("")
                    ForEach(model.warmblyFields, id: \.self.fieldKey) { f in
                        Text(f.text("label", f.text("key"))).tag(f.text("key"))
                    }
                    Text("Contact custom field").tag("custom:")
                }
                if warmbly.hasPrefix("custom:") {
                    if !model.customKeys.isEmpty {
                        Picker("Custom field", selection: Binding(get: { customKey }, set: { customKey = $0; rule["warmbly"] = .string("custom:" + $0) })) {
                            Text("Type below").tag("")
                            ForEach(model.customKeys, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    TextField("Custom field key", text: Binding(get: { customKey }, set: { customKey = $0; rule["warmbly"] = .string("custom:" + $0.trimmedField) }))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                if warmbly.hasPrefix("engagement.") {
                    Text("Engagement fields only push to Salesforce.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                NavigationLink {
                    SalesforceFieldPicker(fields: model.fields(object), writes: rule.text("direction") != "pull",
                                          selected: Binding(get: { salesforce }, set: { rule["salesforce"] = .string($0); normalize() }))
                } label: {
                    LabeledContent("\(object) field", value: salesforce.isEmpty ? "Choose" : (field?.text("label") ?? salesforce))
                }
                TextField("API name, such as Industry or Account.Name", text: Binding(get: { salesforce }, set: {
                    rule["salesforce"] = .string($0.trimmedField); normalize()
                }))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.footnote.monospaced())
            } header: {
                Text("Salesforce field")
            }
            Section {
                Picker("Direction", selection: $rule.string("direction", default: "push")) {
                    ForEach(allowed, id: \.self) { Text(SalesforceFieldMappingView.directionName($0)).tag($0) }
                }
                Picker("When both have a value", selection: $rule.string("policy", default: "if_empty")) {
                    Text("Only fill blanks").tag("if_empty")
                    Text("Always overwrite").tag("overwrite")
                }
            }
        }
        .navigationTitle(draft.index == nil ? "Add field" : "Edit field")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { save(rule); dismiss() }.disabled(!valid)
            }
        }
    }

    private func normalize() {
        if !allowed.contains(rule.text("direction")) { rule["direction"] = .string(allowed[0]) }
    }
}

private extension Dictionary where Key == String, Value == WorkspaceValue {
    var fieldKey: String { text("key") }
}

/// Searchable Salesforce fields; read-only ones are offered only to a rule that reads.
private struct SalesforceFieldPicker: View {
    @Environment(\.dismiss) private var dismiss
    let fields: [WorkspaceDocument]
    let writes: Bool
    @Binding var selected: String
    @State private var search = ""

    var body: some View {
        List {
            let shown = fields.filter {
                search.isEmpty || $0.text("label").localizedCaseInsensitiveContains(search) || $0.text("name").localizedCaseInsensitiveContains(search)
            }
            if shown.isEmpty {
                Text(fields.isEmpty ? "No fields were read from Salesforce. Type the API name instead." : "No matches.")
                    .foregroundStyle(.secondary)
            }
            ForEach(shown, id: \.self.fieldName) { f in
                let readOnly = !f.flag("updateable", true) || f.flag("calculated") || f.text("name").contains(".")
                Button {
                    selected = f.text("name")
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.text("label", f.text("name"))).foregroundStyle(WTheme.ink)
                            Text([f.text("name"), f.text("type"), f.flag("custom") ? "Custom" : "", readOnly ? "Read-only" : ""]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selected == f.text("name") { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep) }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(writes && readOnly)
            }
        }
        .searchable(text: $search, prompt: "Search fields")
        .navigationTitle("Salesforce field")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private extension Dictionary where Key == String, Value == WorkspaceValue {
    var fieldName: String { text("name") }
}

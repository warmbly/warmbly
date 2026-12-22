import SwiftUI

/// Edits one step in isolation (Cancel discards, Done returns the whole node with unknown keys); incomplete settings are flagged on the canvas, as on the web.
struct AutomationNodeEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env
    @State private var node: WorkspaceDocument
    @State private var pendingAction: String?
    let original: WorkspaceDocument
    let trigger: String
    let variables: [String]
    let connections: [WorkspaceDocument]
    let canEdit: Bool
    let done: (WorkspaceDocument) throws -> Void
    @State private var problem: String?

    init(node: WorkspaceDocument, trigger: String = "", variables: [String] = [], connections: [WorkspaceDocument] = [],
         canEdit: Bool = true, done: @escaping (WorkspaceDocument) throws -> Void) {
        _node = State(initialValue: node)
        original = node
        self.trigger = trigger
        self.variables = variables.isEmpty ? AutomationVocabulary.variables(for: trigger) : variables
        self.connections = connections
        self.canEdit = canEdit
        self.done = done
    }

    private var graphProbe: AutomationGraph { AutomationGraph(["nodes": .records([node])]) }

    var body: some View {
        NavigationStack {
            Form {
                header
                if let message = graphProbe.issue(node, trigger: trigger) {
                    Section { Label(message, systemImage: "exclamationmark.circle").foregroundStyle(WTheme.warning) }
                }
                Group {
                    switch node.text("type") {
                    case "condition":
                        AutomationRuleEditor(rule: $node.object("condition"), trigger: trigger, variables: variables)
                    case "stop":
                        Section { Text("Any path that reaches this step ends here. Nothing after it runs.").foregroundStyle(.secondary) }
                    case "action":
                        actionSections
                    default:
                        Section {
                            Text("This step was added in a newer version of Warmbly. The app keeps its settings exactly as they are.")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(!canEdit)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(graphProbe.kindLabel(node))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(canEdit ? "Cancel" : "Close") { dismiss() } }
                if canEdit {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            do {
                                try done(node)
                                dismiss()
                            } catch {
                                problem = error.localizedDescription
                            }
                        }
                    }
                }
            }
            .interactiveDismissDisabled(node != original)
            .alert("Couldn't apply", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK") {}
            } message: { Text(problem ?? "") }
            .confirmationDialog("Change what this step does?", isPresented: Binding(
                get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }
            ), titleVisibility: .visible) {
                Button("Change action", role: .destructive) {
                    if let action = pendingAction { switchAction(to: action) }
                }
                Button("Keep current", role: .cancel) {}
            } message: {
                Text("This step's current settings are cleared.")
            }
        }
    }

    private var header: some View {
        Section {
            HStack(spacing: 12) {
                let tone = graphProbe.tone(node)
                Image(systemName: graphProbe.symbol(node, trigger: trigger))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(tone.color)
                    .frame(width: 36, height: 36)
                    .background(tone.background, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(graphProbe.title(node, trigger: trigger)).font(.headline)
                    if let detail = AutomationVocabulary.actionDescriptions[node.text("action")], node.text("type") == "action" {
                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Actions

    private var usableConnections: [WorkspaceDocument] {
        connections.filter { ["connected", "degraded"].contains($0.text("status")) }
    }

    private var actionChoices: [(group: String, items: [(String, String)])] {
        let native = AutomationVocabulary.nativeActions.filter { !AutomationVocabulary.isAI($0) || env.session.can(.useAI) }
        var providers = Set(usableConnections.map { $0.text("provider") })
        if !AutomationVocabulary.isNative(node.text("action")), let provider = provider(of: node.text("action")) { providers.insert(provider) }
        let integration = providers.sorted().flatMap { AutomationVocabulary.providerActions[$0] ?? [] }
        return [
            ("Warmbly", native.map { ($0, AutomationVocabulary.actionLabel($0)) }),
            ("Integrations", Array(Set(integration)).sorted().map { ($0, AutomationVocabulary.actionLabel($0)) })
        ]
    }

    private func provider(of action: String) -> String? {
        AutomationVocabulary.providerActions.first { $0.value.contains(action) }?.key
    }

    @ViewBuilder private var actionSections: some View {
        Section("Action") {
            Menu {
                ForEach(actionChoices, id: \.group) { group in
                    if !group.items.isEmpty {
                        Section(group.group) {
                            ForEach(group.items, id: \.0) { action, label in
                                Button {
                                    guard action != node.text("action") else { return }
                                    if node.object("config").isEmpty && node.text("connection_id").isEmpty { switchAction(to: action) }
                                    else { pendingAction = action }
                                } label: {
                                    Label(label, systemImage: AutomationVocabulary.actionSymbol(action))
                                }
                            }
                        }
                    }
                }
            } label: {
                LabeledContent("Does", value: AutomationVocabulary.actionLabel(node.text("action")))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            if AutomationVocabulary.isAI(node.text("action")) && !env.session.can(.useAI) {
                Text("Your role can't use AI. You can still adjust this step, and it keeps running as set.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
        }
        let action = node.text("action")
        if AutomationVocabulary.isNative(action) {
            NativeAutomationFields(action: action, trigger: trigger, variables: variables, data: $node.object("config"))
        } else if !action.isEmpty {
            Section("Connection") {
                let provider = provider(of: action)
                let matching = connections.filter { provider == nil || $0.text("provider") == provider }
                Picker("Runs on", selection: $node.optionalText("connection_id")) {
                    if node.text("connection_id").isEmpty { Text("Choose").tag("") }
                    if !node.text("connection_id").isEmpty, !matching.contains(where: { $0.recordID == node.text("connection_id") }) {
                        Text("Unavailable connection").tag(node.text("connection_id"))
                    }
                    ForEach(matching, id: \.recordID) { connection in
                        Text(Self.connectionLabel(connection)).tag(connection.recordID)
                    }
                }
                if matching.isEmpty {
                    Text("Connect \(AutomationVocabulary.providerLabels[provider ?? ""] ?? "this provider") in Integrations first.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if let chosen = matching.first(where: { $0.recordID == node.text("connection_id") }), chosen.text("status") == "degraded" {
                    Text("This connection needs attention in Integrations, so steps using it may fail.")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            }
            IntegrationActionFields(action: action, data: $node.object("config"), variables: variables, connectionID: node.text("connection_id"))
        }
    }

    static func connectionLabel(_ connection: WorkspaceDocument) -> String {
        let provider = AutomationVocabulary.providerLabels[connection.text("provider")] ?? connection.text("provider").workspaceLabel
        let label = connection.text("label")
        return label.isEmpty || label.lowercased() == connection.text("provider") ? provider : "\(provider) · \(label)"
    }

    private func switchAction(to action: String) {
        node["action"] = .string(action)
        node["connection_id"] = nil
        node["config"] = .object(AutomationVocabulary.defaultConfig(action, trigger: trigger))
        if !AutomationVocabulary.isNative(action) {
            let provider = provider(of: action)
            let candidates = usableConnections.filter { $0.text("provider") == provider }
            if candidates.count == 1 { node["connection_id"] = .string(candidates[0].recordID) }
        }
    }
}

// MARK: - Template text

/// A text field for Go-template values with a one-tap way to add an event variable.
struct AutomationTemplateField: View {
    let label: String
    @Binding var text: String
    var variables: [String]
    var long = false
    var prompt = ""
    /// Expressions take `.key`, templates `{{.key}}`; an expression also offers the reference sheet.
    var expression = false
    @State private var selection: TextSelection?
    @State private var reference = false

    init(label: String, text: Binding<String>, variables: [String], long: Bool = false, prompt: String = "", expression: Bool = false) {
        self.label = label
        _text = text
        self.variables = variables
        self.long = long
        self.prompt = prompt
        self.expression = expression
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                if !variables.isEmpty {
                    Menu {
                        ForEach(variables, id: \.self) { key in
                            Button(key) { insert(expression ? ".\(key)" : "{{.\(key)}}") }
                        }
                    } label: {
                        Label("Insert variable", systemImage: "curlybraces").labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Insert a variable into \(label)")
                }
                if expression {
                    Button("Expression reference", systemImage: "questionmark.circle") { reference = true }
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                }
            }
            TextField(prompt.isEmpty ? label : prompt, text: $text, selection: $selection, axis: .vertical)
                .lineLimit(long ? 3...12 : 1...4)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.vertical, 4)
        .sheet(isPresented: $reference) {
            AutomationExpressionReference { snippet in insert(snippet) }
        }
    }

    /// Replaces the selection, or inserts at the cursor; with no cursor the token goes at the end.
    private func insert(_ token: String) {
        TemplateInsertion.insert(token, into: &text, selection: &selection)
    }
}

/// Inserting a token where the cursor is, for template and expression fields.
enum TemplateInsertion {
    static func insert(_ token: String, into text: inout String, selection: inout TextSelection?) {
        var range = text.endIndex..<text.endIndex
        if let selection {
            switch selection.indices {
            case .selection(let current):
                // A selection from an earlier value of the text can sit past its end.
                if current.lowerBound >= text.startIndex, current.upperBound <= text.endIndex { range = current }
            case .multiSelection(let set):
                if let first = set.ranges.first, first.lowerBound >= text.startIndex, first.upperBound <= text.endIndex { range = first }
            @unknown default:
                break
            }
        }
        let offset = text.distance(from: text.startIndex, to: range.lowerBound)
        text.replaceSubrange(range, with: token)
        let cursor = text.index(text.startIndex, offsetBy: offset + token.count)
        selection = TextSelection(insertionPoint: cursor)
    }
}

extension Binding where Value == WorkspaceDocument {
    /// A string binding that removes the key when cleared, so an empty field never stores "".
    func optionalText(_ key: String) -> Binding<String> {
        Binding<String>(get: { wrappedValue.text(key) }, set: { wrappedValue[key] = $0.isEmpty ? nil : .string($0) })
    }
}

// MARK: - Conditions

struct AutomationRuleEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var rule: WorkspaceDocument
    let trigger: String
    var variables: [String] = []

    private var choice: String { AutomationVocabulary.conditionChoice(rule) }

    private var choices: [(String, String)] {
        var out = AutomationVocabulary.fields(for: trigger).map { ($0.key, $0.label) }
        if env.session.can(.useAI) || choice == "__ai__" { out.append(("__ai__", "Ask AI (yes or no)")) }
        out.append(("__random__", "Random split"))
        out.append(("__expression__", "Advanced expression"))
        if !out.contains(where: { $0.0 == choice }) {
            out.append((choice, AutomationVocabulary.legacyConditionFields[choice] ?? choice.workspaceLabel))
        }
        return out
    }

    var body: some View {
        Section {
            Picker("Test", selection: Binding(get: { choice }, set: { picked in
                guard picked != choice else { return }
                rule = AutomationVocabulary.condition(for: picked, trigger: trigger)
            })) {
                ForEach(choices, id: \.0) { Text($0.1).tag($0.0) }
            }
        } header: {
            Text("If")
        } footer: {
            Text("Yes and No are the two paths out of this step.")
        }
        switch rule.text("field") {
        case "random": randomSection
        case "expression": expressionSection
        case "ai": aiSection
        case "field": fieldSection
        default: legacySection
        }
    }

    private var randomSection: some View {
        Section {
            let value = Binding<Double>(get: { Double(rule.int("value", 50)) }, set: { rule["value"] = .integer(Int($0.rounded())) })
            LabeledContent("Yes path", value: "\(rule.int("value", 50))%")
            Slider(value: value, in: 0...100, step: 5) { Text("Share on the Yes path") }
            Stepper("Fine tune", value: Binding(get: { rule.int("value", 50) }, set: { rule["value"] = .integer($0) }), in: 0...100)
        } footer: {
            Text("The same contact always takes the same path.")
        }
    }

    private var expressionSection: some View {
        Section {
            AutomationTemplateField(label: "Expression", text: $rule.string("expression"), variables: variables, long: true,
                                    prompt: #"and (gt .confidence 0.8) (eq .intent "positive")"#, expression: true)
                .font(.body.monospaced())
        } footer: {
            Text("Runs the Yes path when the expression is true. A missing value counts as false.")
        }
    }

    private var aiSection: some View {
        Section {
            TextField("Did the contact agree to a meeting?", text: $rule.string("prompt"), axis: .vertical).lineLimit(2...8)
            LabeledContent("Length", value: "\(rule.text("prompt").count) of 2,000")
                .foregroundStyle(rule.text("prompt").count > 2000 ? WTheme.negative : WTheme.inkSecondary)
        } header: {
            Text("Question")
        } footer: {
            Text(WorkspaceAICost.join("AI answers yes or no from the event.", WorkspaceAICost.charge(env.session.aiMetered, "each run is charged to the workspace's AI balance by usage.")))
        }
    }

    @ViewBuilder private var fieldSection: some View {
        let key = rule.text("key")
        let definition = AutomationVocabulary.field(trigger, key)
        let type = definition?.type ?? .string
        let operators = AutomationVocabulary.operators(for: type)
        let op = rule.text("operator")
        Section {
            if definition == nil {
                TextField("Event field or variable", text: $rule.string("key"))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            Picker("Comparison", selection: Binding(get: { op }, set: { value in
                rule["operator"] = .string(value)
                if value == "exists" || value == "is_true" { rule["value"] = nil }
            })) {
                if !operators.contains(op) { Text(AutomationVocabulary.operatorLabels[op] ?? op.workspaceLabel).tag(op) }
                ForEach(operators, id: \.self) { Text(AutomationVocabulary.operatorLabels[$0] ?? $0).tag($0) }
            }
            if op != "exists" && op != "is_true" {
                valueEditor(key: key, type: type, options: definition?.options ?? [], suggestions: definition?.suggestions ?? [])
            }
        }
    }

    @ViewBuilder private func valueEditor(key: String, type: AutomationVocabulary.ValueType, options: [(String, String)],
                                          suggestions: [String]) -> some View {
        switch type {
        case .choice:
            Picker("Value", selection: $rule.string("value")) {
                if rule.text("value").isEmpty { Text("Choose").tag("") }
                if !rule.text("value").isEmpty, !options.contains(where: { $0.0 == rule.text("value") }) {
                    Text(rule.text("value")).tag(rule.text("value"))
                }
                ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            }
        case .number where AutomationVocabulary.isConfidence(key):
            let percent = Binding<Double>(get: { (Double(rule.text("value")) ?? 0) * 100 },
                                          set: { rule["value"] = .number(Decimal(($0 / 100 * 100).rounded() / 100)) })
            LabeledContent("Value", value: "\(Int(percent.wrappedValue.rounded()))%")
            Slider(value: percent, in: 0...100, step: 1) { Text("Confidence") }
        case .number:
            LabeledContent("Value") {
                TextField("0", value: Binding<Decimal?>(get: {
                    if case .number(let n) = rule["value"] { return n }
                    return Decimal(string: rule.text("value"))
                }, set: { rule["value"] = $0.map(WorkspaceValue.number) }), format: .number)
                .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
            }
        case .list:
            TextField("Value", text: $rule.string("value")).textInputAutocapitalization(.never)
            if !suggestions.isEmpty {
                Menu("Common values") {
                    ForEach(suggestions, id: \.self) { value in Button(value) { rule["value"] = .string(value) } }
                }
            }
        case .bool, .string:
            TextField("Value", text: $rule.string("value")).textInputAutocapitalization(.never).autocorrectionDisabled()
        }
    }

    /// Older saved flows used a semantic field; it still runs and keeps its settings.
    private var legacySection: some View {
        Section {
            let op = rule.text("operator")
            Picker("Comparison", selection: $rule.string("operator")) {
                ForEach(["equals", "not_equals", "contains", "gte", "lte", "exists", "is_true"], id: \.self) {
                    Text(AutomationVocabulary.operatorLabels[$0] ?? $0).tag($0)
                }
                if !["equals", "not_equals", "contains", "gte", "lte", "exists", "is_true"].contains(op) { Text(op).tag(op) }
            }
            if op != "exists" && op != "is_true" {
                TextField("Value", text: $rule.string("value")).textInputAutocapitalization(.never)
            }
        } footer: {
            Text("This condition uses an older format. It keeps working; choose a field above to switch to the current one.")
        }
    }
}

struct AutomationExpressionReference: View {
    @Environment(\.dismiss) private var dismiss
    var insert: ((String) -> Void)?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Automations use Go templates. Event values take a leading dot, like {{.contact_email}}. Use gtf and ltf when a number might arrive as text. A broken template never fails a run; it falls back to the literal text.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(AutomationVocabulary.reference, id: \.0) { title, snippets in
                    Section(title) {
                        ForEach(snippets) { snippet in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(snippet.code).font(.callout.monospaced()).textSelection(.enabled)
                                    Spacer()
                                    if let insert {
                                        Button("Insert") { insert(snippet.code); dismiss() }
                                            .buttonStyle(.borderless)
                                            .accessibilityLabel("Insert \(snippet.label)")
                                    }
                                }
                                Text(snippet.label).font(.subheadline)
                                if let note = snippet.note { Text(note).font(.footnote).foregroundStyle(.secondary) }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("Expression reference")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

// MARK: - Native actions

private struct NativeAutomationFields: View {
    let action: String
    let trigger: String
    let variables: [String]
    @Binding var data: WorkspaceDocument

    var body: some View {
        switch action {
        case "warmbly.add_tag", "warmbly.remove_tag":
            Section {
                WorkspaceFields(data: $data, fields: [.init("category_id", "Contact label", .one(.labels), required: true)])
            }
        case "warmbly.label_email":
            Section {
                WorkspaceFields(data: $data, fields: [.init("label_ids", "Conversation labels", .many(.labels), required: true)])
            } footer: {
                Text(AutomationVocabulary.carriesThread(trigger) ? "Applied to the conversation the contact replied on."
                    : "Only a Prospect replies trigger has a conversation to label.")
            }
        case "warmbly.unsubscribe":
            Section { Text("Unsubscribes the event's contact from the campaign in the event.").foregroundStyle(.secondary) }
        case "warmbly.run_automation":
            Section {
                WorkspaceFields(data: $data, fields: [.init("automation_id", "Automation to run", .one(.automations), required: true)])
            } footer: {
                Text("It runs with this event's data. Chains stop after five automations, and a flow can't run itself.")
            }
        case "warmbly.create_task":
            Section("Task") {
                AutomationTemplateField(label: "Title", text: $data.optionalText("task_title"), variables: variables)
                WorkspaceFields(data: $data, fields: [
                    .init("task_type", "Type", .choice(["todo", "email", "call", "meeting", "follow_up"])),
                    .init("task_priority", "Priority", .choice(["low", "medium", "high", "urgent"])),
                    .init("task_due_offset_days", "Days until due", .number),
                    .init("task_assigned_to", "Assignee", .one(.members)), .init("task_assigned_team_id", "Team", .one(.teams))
                ])
            }
        case "warmbly.create_deal", "warmbly.move_deal_stage":
            Section("Pipeline") {
                WorkspaceDealStage(data: $data, pipeline: "deal_pipeline_id", stage: "deal_stage_id")
            }
            if action == "warmbly.create_deal" {
                Section("Deal") {
                    AutomationTemplateField(label: "Name", text: $data.optionalText("deal_name"), variables: variables)
                    WorkspaceFields(data: $data, fields: [.init("deal_value", "Value", .decimal), .init("deal_currency", "Currency")])
                }
            }
        case "warmbly.set_variables":
            Section {
                AutomationPairs(rows: $data.rows("set_vars"), noun: "variable", variables: variables)
            } footer: {
                Text("Later steps read each one as {{.name}}.")
            }
        case "warmbly.fire_event":
            Section("Event") {
                AutomationTemplateField(label: "Event name", text: $data.string("event_name"), variables: variables)
                AutomationPairs(rows: $data.rows("event_fields"), noun: "field", variables: variables)
            }
        case "warmbly.upsert_contact":
            Section("Contact") {
                AutomationTemplateField(label: "Email *", text: $data.string("email"), variables: variables)
                AutomationTemplateField(label: "First name", text: $data.optionalText("first_name"), variables: variables)
                AutomationTemplateField(label: "Last name", text: $data.optionalText("last_name"), variables: variables)
                AutomationTemplateField(label: "Company", text: $data.optionalText("company"), variables: variables)
                AutomationTemplateField(label: "Phone", text: $data.optionalText("phone"), variables: variables)
                WorkspaceFields(data: $data, fields: [
                    .init("if_exists", "If the contact exists", .options([("update", "Fill in what's missing"), ("skip", "Leave it as it is")]))
                ])
            }
            Section("Custom fields") {
                AutomationPairs(rows: $data.rows("custom_fields"), noun: "custom field", variables: variables)
            }
            Section("Then") {
                WorkspaceFields(data: $data, fields: [
                    .init("category_ids", "Labels", .many(.labels)), .init("segment_ids", "Segments", .many(.segments)),
                    .init("campaign_id", "Enroll in campaign", .one(.campaigns))
                ])
            }
        case "warmbly.add_to_campaign":
            Section {
                WorkspaceFields(data: $data, fields: [.init("campaign_id", "Campaign", .one(.campaigns), required: true)])
            } footer: {
                Text("Sending still follows the campaign's mailboxes, daily caps and spacing.")
            }
        case "warmbly.ai_step", AutomationGraph.switchAction:
            AutomationAIFields(data: $data, branching: action == AutomationGraph.switchAction, variables: variables)
        default:
            Section { Text("This action keeps its saved settings.").foregroundStyle(.secondary) }
        }
    }
}

/// Name and template value rows, edited in a sheet so Cancel leaves them untouched.
private struct AutomationPairs: View {
    @Binding var rows: [WorkspaceDocument]
    let noun: String
    let variables: [String]

    var body: some View {
        OrderedFields(noun, rows: $rows, limit: 50, initial: { ["key": .string(""), "value": .string("")] },
                      title: { $0.text("key").isEmpty ? "" : $0.text("key") + " = " + $0.text("value") },
                      validate: { !$0.text("key").trimmedField.isEmpty }) { pair in
            WorkspaceFields(data: pair, fields: [.init("key", "Name", required: true)])
            AutomationTemplateField(label: "Value", text: pair.string("value"), variables: variables, long: true)
        }
    }
}

private struct AutomationAIFields: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var data: WorkspaceDocument
    var branching: Bool
    let variables: [String]

    var body: some View {
        if branching {
            Section {
                Picker("Decide using", selection: $data.string("switch_on", default: "ai")) {
                    Text("AI").tag("ai")
                    Text("A value").tag("value")
                }
                .pickerStyle(.segmented)
                WorkspaceStringList(title: "Cases (at least two)", values: $data.strings("cases"))
            } header: {
                Text("Switch")
            } footer: {
                Text("Each case gets its own path. Renaming a case keeps the steps under it.")
            }
            if data.text("switch_on", "ai") == "value" {
                Section {
                    AutomationTemplateField(label: "Value to match", text: $data.string("switch_value"), variables: variables)
                } footer: {
                    Text("Takes the path whose case matches the value, ignoring case. Free, with no AI call.")
                }
            } else {
                instruction
            }
        } else {
            Section {
                Picker("Mode", selection: $data.string("mode", default: "agent")) {
                    Text("Agent").tag("agent")
                    Text("Classify").tag("classify")
                    Text("Extract").tag("extract")
                    Text("Generate").tag("generate")
                }
                switch data.text("mode", "agent") {
                case "classify": WorkspaceStringList(title: "Labels (at least two)", values: $data.strings("labels"))
                case "extract": WorkspaceStringList(title: "Values to extract", values: $data.strings("output_keys"))
                case "agent": AIAgentPermissions(data: $data, automation: true)
                default: EmptyView()
                }
            } header: {
                Text("AI step")
            } footer: {
                Text(modeHint)
            }
            instruction
        }
        Section {
            WorkspaceFields(data: $data, fields: [.init("output_key", "Save the result as")])
        } footer: {
            Text(WorkspaceAICost.join("Later steps read the result as {{.name}}.", WorkspaceAICost.charge(env.session.aiMetered, "every AI run is charged to the workspace's AI balance by usage, including test runs.")))
        }
    }

    private var modeHint: String {
        switch data.text("mode", "agent") {
        case "agent": "The agent chooses among the actions you allow, all reversible. It can't send or reply."
        case "classify": "Picks one label for the event."
        case "extract": "Pulls named values out of the event for later steps."
        default: "Writes text for later steps to use."
        }
    }

    private var instruction: some View {
        Section("Instruction") {
            AutomationTemplateField(label: "What AI should do", text: $data.string("instruction"), variables: variables, long: true)
            WorkspaceFields(data: $data, fields: [.init("thinking", "Extended thinking", .toggle), .init("web_search", "Web search", .toggle)])
        }
    }
}

struct AIAgentPermissions: View {
    @Binding var data: WorkspaceDocument
    var automation: Bool

    var body: some View {
        let prefix = automation ? "warmbly." : ""
        let names = ["add_tag", "remove_tag", "create_task", "create_deal", "move_deal_stage", "label_email", "unsubscribe"]
            + (automation ? ["set_variables"] : ["add_to_segment", "remove_from_segment"])
        WorkspaceChecks(title: "Allowed actions", options: names.map {
            (prefix + $0, AutomationVocabulary.actionLabels[prefix + $0] ?? $0.workspaceLabel)
        }, selected: $data.strings("allowed_actions"))
        let pools = [("add_tag", "ai_add_tags", "Labels to add"), ("remove_tag", "ai_remove_tags", "Labels to remove"),
                     ("label_email", "ai_labels", "Conversation labels")]
        ForEach(pools, id: \.0) { action, key, title in
            if data.strings("allowed_actions").contains(prefix + action) {
                ReferencePool(title: title, rows: $data.rows(key))
            }
        }
        Toggle("Allow new labels", isOn: $data.flag("ai_allow_create_tags"))
    }
}

private struct ReferencePool: View {
    let title: String
    @Binding var rows: [WorkspaceDocument]
    @State private var names: [String: String] = [:]

    var body: some View {
        NavigationLink {
            WorkspacePicker(title: title, source: .labels, multiple: true, selected: Binding(
                get: { rows.map(\.recordID) },
                set: { ids in
                    let previous = rows
                    rows = ids.map { id in
                        ["id": .string(id), "name": .string(names[id] ?? previous.first { $0.recordID == id }?.displayTitle ?? id)]
                    }
                }
            ), names: $names)
        } label: {
            LabeledContent(title, value: rows.isEmpty ? "Any label" : "\(rows.count) allowed")
        }
    }
}

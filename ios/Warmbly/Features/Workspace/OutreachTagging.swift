import SwiftUI

/// The workspace's own tagging questions, in the order they are asked; each is edited apart and joins the list only when complete.
struct OutreachQuestionList: View {
    @Binding var questions: [WorkspaceDocument]
    /// The questions as last saved, whose labels stay valid even if a built-in label takes the name later.
    let saved: [WorkspaceDocument]
    @State private var editing: Editing?
    @State private var removing: WorkspaceDocument?

    private struct Editing: Identifiable {
        let id = UUID()
        /// The row as opened, to find it again if the list moved meanwhile; nil for a new question.
        let original: WorkspaceDocument?
        let draft: WorkspaceDocument
    }

    var body: some View {
        Section {
            if questions.isEmpty {
                Text("None yet.").foregroundStyle(.secondary)
            }
            ForEach(WorkspaceKeyedRow.key(questions)) { item in
                let i = item.index, row = item.row
                HStack(spacing: 8) {
                    Text("\(i + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).accessibilityHidden(true)
                    Button { open(row) } label: { OutreachQuestionRow(question: row).contentShape(Rectangle()) }
                        .buttonStyle(.borderless)
                        .accessibilityHint("Edit question \(i + 1)")
                    Menu {
                        Button("Edit", systemImage: "pencil") { open(row) }
                        if i > 0 { Button("Ask earlier", systemImage: "arrow.up") { move(row, by: -1) } }
                        if i + 1 < questions.count { Button("Ask later", systemImage: "arrow.down") { move(row, by: 1) } }
                        Button("Remove", systemImage: "trash", role: .destructive) { removing = row }
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Options for question \(i + 1)")
                }
            }
            Button("Add a question", systemImage: "plus") {
                editing = Editing(original: nil, draft: [
                    "id": .string(OutreachRules.newQuestionID()), "type": .string("yes_no"), "question": .string(""),
                    "label": .string(""), "action": .object(["type": .string("")]),
                ])
            }
            .frame(minHeight: 44)
            .disabled(questions.count >= OutreachRules.questionsMax)
        } header: {
            Text("Your questions · \(questions.count) of \(OutreachRules.questionsMax)")
        } footer: {
            Text("Ask something the built-in labels don't. Each question files a label of its own and can hold, stop or open a task. Every question is asked of every classified reply, so the count is capped. Nothing runs until you save the rules.")
        }
        .sheet(item: $editing) { item in
            OutreachQuestionEditor(isNew: item.original == nil, initial: item.draft, taken: taken(except: item.original),
                                   kept: OutreachRules.keptLabels(saved)) { apply($0, replacing: item.original) }
        }
        .confirmationDialog("Remove this question?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { row in
            Button("Remove question", role: .destructive) { questions.removeAll { $0 == row } }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text("\"\(row.text("question"))\" stops being asked once you save the rules, and its labels are no longer filed on new replies.")
        }
    }

    /// Opens a copy; a saved question keeps its id unless it never had a valid one.
    private func open(_ row: WorkspaceDocument) {
        var draft = row
        if !OutreachRules.validQuestionID(row.text("id")) { draft["id"] = .string(OutreachRules.newQuestionID()) }
        editing = Editing(original: row, draft: draft)
    }

    private func move(_ row: WorkspaceDocument, by offset: Int) {
        guard let i = questions.firstIndex(of: row), questions.indices.contains(i + offset) else { return }
        questions.swapAt(i, i + offset)
    }

    /// Labels other questions already file, as the server compares them.
    private func taken(except original: WorkspaceDocument?) -> Set<String> {
        var others = questions
        if let original, let i = others.firstIndex(of: original) { others.remove(at: i) }
        return Set(others.flatMap(OutreachRules.labels(of:)).map { OutreachRules.labelName($0).lowercased() })
    }

    private func apply(_ updated: WorkspaceDocument, replacing original: WorkspaceDocument?) {
        guard let original else {
            if questions.count < OutreachRules.questionsMax { questions.append(updated) }
            return
        }
        if let i = questions.firstIndex(of: original) { questions[i] = updated }
    }
}

/// One question in its own sheet: Done stays off until the server would accept it, and Cancel asks before dropping work.
private struct OutreachQuestionEditor: View {
    @Environment(\.dismiss) private var dismiss
    let isNew: Bool
    let initial: WorkspaceDocument
    let taken: Set<String>
    let kept: Set<String>
    let save: (WorkspaceDocument) -> Void
    @State private var draft: WorkspaceDocument
    @State private var confirmDiscard = false
    @State private var removingChoice: Int?

    init(isNew: Bool, initial: WorkspaceDocument, taken: Set<String>, kept: Set<String>, save: @escaping (WorkspaceDocument) -> Void) {
        self.isNew = isNew
        self.initial = initial
        self.taken = taken
        self.kept = kept
        self.save = save
        _draft = State(initialValue: initial)
    }

    private var problems: [String] { OutreachRules.questionProblems(draft, taken: taken, kept: kept) }
    private var dirty: Bool { draft != initial }
    private var choice: Bool { draft.text("type") == "choice" }
    private var choices: [WorkspaceDocument] { draft.rows("choices") }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Answer", selection: Binding(get: { draft.text("type", "yes_no") }, set: setType)) {
                        Text("Yes or no").tag("yes_no")
                        Text("Choice").tag("choice")
                        if !["yes_no", "choice"].contains(draft.text("type")) { Text(draft.text("type").workspaceLabel).tag(draft.text("type")) }
                    }
                    .pickerStyle(.segmented)
                    .frame(minHeight: 44)
                } footer: {
                    if !choice && !choices.isEmpty {
                        Text("As a yes or no question, its \(choices.count) options are dropped when you tap Done. Switch back to Choice to keep them.")
                            .foregroundStyle(WTheme.warning)
                    } else {
                        Text(choice ? "The classifier picks the one option that fits and files that option's label." : "A yes files the label and runs the action; a no does nothing.")
                    }
                }
                Section {
                    OutreachLine(title: "Question", placeholder: "Does the reply mention a competitor?", text: $draft.string("question"),
                                 limit: OutreachRules.questionMaxLength)
                    OutreachToggle(title: "Also ask automated mail",
                                   detail: "Asked of automated notifications too. A match labels the conversation and keeps it in the inbox; it never acts on one.",
                                   isOn: $draft.flag("automated"))
                } footer: {
                    Text("Asked of each classified reply alongside the built-in questions, in the same call.")
                }
                if choice {
                    ForEach(Array(choices.indices), id: \.self) { i in
                        Section {
                            OutreachLabelField(text: choiceBinding(i).string("label"))
                            OutreachLine(title: "Description", placeholder: "When this option applies", text: choiceBinding(i).string("description"),
                                         limit: OutreachRules.choiceDescriptionMaxLength)
                            OutreachActionPicker(action: choiceBinding(i).object("action"))
                            Button("Remove option", systemImage: "trash", role: .destructive) { askRemoveChoice(i) }
                                .frame(minHeight: 44)
                        } header: {
                            Text("Option \(i + 1)")
                        }
                    }
                    Section {
                        Button("Add an option", systemImage: "plus") {
                            draft["choices"] = .records(choices + [blankChoice])
                        }
                        .frame(minHeight: 44)
                        .disabled(choices.count >= OutreachRules.choicesMax)
                    } footer: {
                        Text("\(OutreachRules.choicesMin) to \(OutreachRules.choicesMax) options; this has \(choices.count).")
                    }
                } else {
                    Section("When the answer is yes") {
                        OutreachLabelField(text: $draft.string("label"))
                        OutreachActionPicker(action: $draft.object("action"))
                    }
                }
                if !problems.isEmpty {
                    Section(isNew ? "Before you can add it" : "Before you can keep it") {
                        ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.circle").foregroundStyle(WTheme.negative) }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(isNew ? "New question" : "Edit question")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if dirty { confirmDiscard = true } else { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Add" : "Done") {
                        save(OutreachRules.finalized(draft))
                        dismiss()
                    }
                    .disabled(!problems.isEmpty)
                }
            }
            .interactiveDismissDisabled(dirty)
            .confirmationDialog(isNew ? "Discard this question?" : "Discard your changes to this question?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
            .confirmationDialog("Remove this option?", isPresented: Binding(get: { removingChoice != nil }, set: { if !$0 { removingChoice = nil } }),
                                titleVisibility: .visible, presenting: removingChoice) { i in
                Button("Remove option", role: .destructive) { removeChoice(i) }
                Button("Cancel", role: .cancel) {}
            } message: { i in
                Text("Option \(i + 1) and what you typed for it are removed from this question.")
            }
        }
    }

    private var blankChoice: WorkspaceDocument { ["label": .string(""), "description": .string(""), "action": .object(["type": .string("")])] }

    /// Switching to a choice offers two empty options; nothing typed is dropped until Done.
    private func setType(_ type: String) {
        draft["type"] = .string(type)
        if type == "choice", choices.count < OutreachRules.choicesMin {
            draft["choices"] = .records(choices + Array(repeating: blankChoice, count: OutreachRules.choicesMin - choices.count))
        }
    }

    private func choiceBinding(_ i: Int) -> Binding<WorkspaceDocument> {
        Binding(get: { choices.indices.contains(i) ? choices[i] : [:] }, set: { value in
            var rows = choices
            guard rows.indices.contains(i) else { return }
            rows[i] = value
            draft["choices"] = .records(rows)
        })
    }

    /// An empty option goes at once; one with anything typed asks first.
    private func askRemoveChoice(_ i: Int) {
        guard choices.indices.contains(i) else { return }
        let c = choices[i]
        if c.text("label").trimmedField.isEmpty && c.text("description").trimmedField.isEmpty { removeChoice(i) } else { removingChoice = i }
    }

    private func removeChoice(_ i: Int) {
        var rows = choices
        guard rows.indices.contains(i) else { return }
        rows.remove(at: i)
        draft["choices"] = .records(rows)
    }
}

/// A label as typed, with the name it will be filed under.
private struct OutreachLabelField: View {
    @Binding var text: String

    var body: some View {
        let filed = OutreachRules.labelName(text)
        let count = OutreachRules.length(filed)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Label").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Text("\(count)/\(OutreachRules.labelMaxLength)").font(.caption.monospacedDigit())
                    .foregroundStyle(count > OutreachRules.labelMaxLength ? WTheme.negative : .secondary)
                    .accessibilityLabel("\(count) of \(OutreachRules.labelMaxLength) characters")
            }
            TextField("Competitor", text: $text)
            Text(filed.isEmpty ? "Files as nothing yet. Use letters or digits." : "Files as \"\(filed)\"")
                .font(.footnote)
                .foregroundStyle(filed == text || filed.isEmpty ? Color.secondary : WTheme.warning)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}

/// What a match does, with the hold length and a plain account of the effect.
private struct OutreachActionPicker: View {
    @Binding var action: WorkspaceDocument

    var body: some View {
        let type = action.text("type")
        let days = action.int("hold_days", OutreachRules.questionHoldDefault)
        Picker("Then", selection: Binding(get: { type }, set: { next in
            action["type"] = .string(next)
            if next == "hold" {
                if action["hold_days"] == nil { action["hold_days"] = .integer(OutreachRules.questionHoldDefault) }
            } else {
                action["hold_days"] = nil
            }
        })) {
            if !OutreachRules.actions.contains(where: { $0.id == type }) { Text(type.workspaceLabel).tag(type) }
            ForEach(OutreachRules.actions, id: \.id) { Text($0.label).tag($0.id) }
        }
        .frame(minHeight: 44)
        if type == "hold" {
            OutreachCount(title: "Hold for", unit: "days", range: OutreachRules.questionHold, fallback: OutreachRules.questionHoldDefault,
                          value: action["hold_days"]) { action["hold_days"] = $0 }
        }
        Text(OutreachRules.actionDetail(type, days: days)).font(.footnote).foregroundStyle(.secondary)
    }
}

/// The languages tagging reads mail in, by name; adding is a tap, removing asks first.
struct OutreachLanguagePicker: View {
    @Binding var codes: [String]
    @State private var search = ""
    @State private var removing: String?

    private var catalog: [(code: String, name: String)] {
        let query = search.trimmedField.lowercased()
        return query.isEmpty ? OutreachRules.languages
            : OutreachRules.languages.filter { $0.name.lowercased().contains(query) || $0.code == query }
    }

    private func detail(_ code: String) -> String {
        if code == "en" { return "Read by default" }
        if !OutreachRules.knownLanguage(code) { return "Not in this app's list; kept as saved" }
        return OutreachRules.offlineRuleLanguages.contains(code) ? "Offline rules and classifier hint" : "Classifier hint only"
    }

    var body: some View {
        List {
            Section {
                if codes.isEmpty {
                    Text("None chosen. Tagging reads English, German, French, Spanish, Italian and Dutch out of the box, and nothing about another language is used until you add it.")
                        .foregroundStyle(.secondary)
                }
                ForEach(codes, id: \.self) { code in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(OutreachRules.languageName(code))
                            Text(detail(code)).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove", systemImage: "minus.circle", role: .destructive) { removing = code }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .frame(width: 44, height: 44)
                            .accessibilityLabel("Remove \(OutreachRules.languageName(code))")
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Chosen")
            } footer: {
                Text("With offline rules, tagging also cuts the quoted history and recognises away messages and bounce notices in that language before asking. The rest are only named to the classifier so it knows what to expect.")
            }
            Section("Add a language") {
                ForEach(catalog, id: \.code) { language in
                    let chosen = codes.contains(language.code)
                    Button {
                        if !chosen { codes.append(language.code) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(language.name).foregroundStyle(WTheme.ink)
                                Text(detail(language.code)).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: chosen ? "checkmark.circle.fill" : "plus.circle")
                                .foregroundStyle(chosen ? WTheme.accentDeep : .secondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .disabled(chosen)
                    .accessibilityLabel(language.name)
                    .accessibilityValue(chosen ? "Added" : detail(language.code))
                }
                if catalog.isEmpty { Text("No language matches.").foregroundStyle(.secondary) }
            }
        }
        .searchable(text: $search, prompt: "Search languages")
        .navigationTitle("Tagging languages")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Remove \(removing.map(OutreachRules.languageName) ?? "this language")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { code in
            Button("Remove", role: .destructive) { codes.removeAll { $0 == code } }
            Button("Cancel", role: .cancel) {}
        } message: { code in
            Text(OutreachRules.knownLanguage(code)
                 ? "Once you save the rules, tagging stops reading \(OutreachRules.languageName(code)) with its own vocabulary."
                 : "This code came from the server and isn't in this app's list. Once you save, it is gone from the workspace's languages.")
        }
    }
}

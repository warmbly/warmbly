import SwiftUI
import UIKit

/// What the canvas and palette hand to a drop: an existing block or a new one from the palette.
enum FormDragItem {
    static let blockPrefix = "warmbly-form-block:"
    static let palettePrefix = "warmbly-form-palette:"

    case block(String)
    case palette(FormBlockKind)

    init?(_ payload: String) {
        if payload.hasPrefix(Self.blockPrefix) {
            self = .block(String(payload.dropFirst(Self.blockPrefix.count)))
        } else if payload.hasPrefix(Self.palettePrefix), let kind = FormBlockKind(rawValue: String(payload.dropFirst(Self.palettePrefix.count))) {
            self = .palette(kind)
        } else {
            return nil
        }
    }
}

/// The live canvas: the form as visitors see it, with touch selection, quick actions and drag to reorder.
struct FormBuildCanvas: View {
    @Bindable var store: FormEditorStore
    let canEdit: Bool
    let compact: Bool
    var inspect: (String) -> Void
    var insert: (Int) -> Void
    @State private var target: Int?
    @State private var pendingDelete: String?

    private var look: FormLook { FormLook(store.design) }
    private var fields: [WorkspaceDocument] { store.fields }

    var body: some View {
        ScrollView {
            FormSurface(look: look, assets: FormAssets(store.server), compact: compact) {
                if fields.isEmpty { emptyState }
                let index = fields.enumerated().reduce(into: [String: Int]()) { map, pair in
                    if map[pair.element.recordID] == nil { map[pair.element.recordID] = pair.offset }
                }
                let pages = FormPaging.pageNumbers(fields)
                ForEach(Array(FormPaging.rows(fields).enumerated()), id: \.offset) { _, row in
                    FormRowLayout(gap: look.gap) {
                        ForEach(row, id: \.recordID) { field in
                            let position = index[field.recordID] ?? 0
                            block(field, position: position, page: pages.indices.contains(position) ? pages[position] : 1)
                        }
                    }
                }
                if store.draft.flag("captcha_enabled") && store.config.flag("captcha_available") {
                    Label("Spam protection challenge appears here", systemImage: "checkmark.shield")
                        .font(.footnote).foregroundStyle(look.placeholder)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        .overlay(RoundedRectangle(cornerRadius: look.inputRadius)
                            .strokeBorder(look.inputBorder, style: .init(lineWidth: 1, dash: [4, 3])))
                }
                endZone
            }
            .padding(.bottom, 80)
        }
        .background(WTheme.surface)
        .contentShape(Rectangle())
        .onTapGesture { store.selection = nil }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let pendingDelete { store.remove([pendingDelete]) }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("Answers already collected for it stay in submissions. Undo brings it back until you leave.")
        }
    }

    private var deleteTitle: String {
        let field = fields.first { $0.recordID == pendingDelete } ?? [:]
        return "Delete \(Self.name(field))?"
    }

    static func name(_ field: WorkspaceDocument) -> String {
        let kind = FormBlockKind(field: field)
        let label = field.text("label").trimmedField
        return label.isEmpty ? kind.label : label
    }

    @ViewBuilder private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.dashed").font(.title).accessibilityHidden(true)
            Text(canEdit ? "Add your first field" : "This form has no fields yet.").font(.headline)
            if canEdit {
                Button("Add field", systemImage: "plus") { insert(0) }.buttonStyle(.borderedProminent)
            }
        }
        .foregroundStyle(look.placeholder)
        .frame(maxWidth: .infinity, minHeight: 160)
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(target == 0 ? look.accent : look.inputBorder,
                                                                 style: .init(lineWidth: 2, dash: [6, 4])))
        .dropDestination(for: String.self) { items, _ in drop(items, at: 0) } isTargeted: { target = $0 ? 0 : nil }
    }

    private var endZone: some View {
        VStack(alignment: look.centered ? .center : .leading, spacing: 8) {
            caret(target == fields.count && !fields.isEmpty)
            FormSubmitButton(look: look)
            if canEdit && !fields.isEmpty {
                Button("Add block at the end", systemImage: "plus.circle") { insert(fields.count) }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(look.accent)
                    .frame(minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity, alignment: look.centered ? .center : .leading)
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { items, _ in drop(items, at: fields.count) } isTargeted: { over in
            if over { target = fields.count } else if target == fields.count { target = nil }
        }
    }

    private func caret(_ visible: Bool) -> some View {
        Capsule().fill(look.accent).frame(height: 3).opacity(visible ? 1 : 0).accessibilityHidden(true)
    }

    @ViewBuilder private func block(_ field: WorkspaceDocument, position: Int, page: Int) -> some View {
        let id = field.recordID
        let selected = store.selection == id
        let kind = FormBlockKind(field: field)
        VStack(alignment: .leading, spacing: 6) {
            caret(target == position)
            FormBlockView(field: field, look: look, pageNumber: kind == .pageBreak ? page : 0, builder: true)
                .padding(8)
                .background(selected ? look.accent.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? look.accent : .clear, lineWidth: 2))
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .onTapGesture {
                    guard canEdit else { return }
                    if selected { inspect(id) } else { store.selection = id }
                }
            if selected && canEdit { quickActions(field, position: position) }
        }
        .modifier(BlockDragging(enabled: canEdit, payload: FormDragItem.blockPrefix + id, title: Self.name(field), symbol: kind.symbol))
        .dropDestination(for: String.self) { items, _ in drop(items, at: position) } isTargeted: { over in
            if over { target = position } else if target == position { target = nil }
        }
        .contextMenu { if canEdit { menu(field, position: position) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(field, page: page))
        .accessibilityHint(canEdit ? (selected ? "Double-tap to edit its settings." : "Double-tap to select.") : "")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            guard canEdit else { return }
            if selected { inspect(id) } else { store.selection = id }
        }
        .accessibilityActions {
            if canEdit {
                Button("Edit settings") { inspect(id) }
                if position > 0 { Button("Move up") { store.step(id, by: -1); announce("Moved up") } }
                if position < fields.count - 1 { Button("Move down") { store.step(id, by: 1); announce("Moved down") } }
                Button("Duplicate") { store.duplicate(id) }
                if kind != .pageBreak && store.pageCount > 1 {
                    ForEach(1...store.pageCount, id: \.self) { number in
                        if number != page { Button("Move to page \(number)") { store.move(id, toPage: number); announce("Moved to page \(number)") } }
                    }
                }
                Button("Insert block above") { insert(position) }
                Button("Insert block below") { insert(position + 1) }
                Button("Delete") { pendingDelete = id }
            }
        }
    }

    private func accessibilityLabel(_ field: WorkspaceDocument, page: Int) -> String {
        let kind = FormBlockKind(field: field)
        var parts = ["\(Self.name(field)), \(kind.label)"]
        if field.flag("required") { parts.append("required") }
        if field.text("width") == "half" { parts.append("half width") }
        if store.pageCount > 1 { parts.append("page \(page)") }
        return parts.joined(separator: ", ")
    }

    private func announce(_ text: String) {
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private func quickActions(_ field: WorkspaceDocument, position: Int) -> some View {
        let id = field.recordID
        return HStack(spacing: 4) {
            QuickButton("Settings", "slider.horizontal.3") { inspect(id) }
            QuickButton("Move up", "arrow.up") { store.step(id, by: -1) }.disabled(position == 0)
            QuickButton("Move down", "arrow.down") { store.step(id, by: 1) }.disabled(position >= fields.count - 1)
            QuickButton("Duplicate", "plus.square.on.square") { store.duplicate(id) }
                .disabled(fields.count >= FormLimits.maxFields)
            QuickButton("Insert below", "plus") { insert(position + 1) }
            QuickButton("Delete", "trash", destructive: true) { pendingDelete = id }
        }
        .padding(4)
        .background(.regularMaterial, in: Capsule())
        .environment(\.colorScheme, .light)
        .accessibilityHidden(true)
    }

    @ViewBuilder private func menu(_ field: WorkspaceDocument, position: Int) -> some View {
        let id = field.recordID
        let kind = FormBlockKind(field: field)
        Button("Settings", systemImage: "slider.horizontal.3") { inspect(id) }
        Button("Duplicate", systemImage: "plus.square.on.square") { store.duplicate(id) }
        Divider()
        Button("Move up", systemImage: "arrow.up") { store.step(id, by: -1) }.disabled(position == 0)
        Button("Move down", systemImage: "arrow.down") { store.step(id, by: 1) }.disabled(position >= fields.count - 1)
        if kind != .pageBreak {
            Menu("Move to page", systemImage: "rectangle.split.1x2") {
                ForEach(1...max(store.pageCount, 1), id: \.self) { page in
                    Button("Page \(page)") { store.move(id, toPage: page) }
                }
                Button("New page", systemImage: "plus") { store.move(id, toPage: store.pageCount + 1) }
            }
        }
        Menu("Insert", systemImage: "plus") {
            Button("Above") { insert(position) }
            Button("Below") { insert(position + 1) }
        }
        if kind.isInput && kind != .hidden {
            if field.text("width") == "half" {
                Button("Full width", systemImage: "rectangle") { store.setWidth(id, half: false) }
            } else {
                Button("Half width", systemImage: "rectangle.split.2x1") { store.setWidth(id, half: true) }
                if fields.indices.contains(position + 1), FormBlockKind(field: fields[position + 1]).isVisibleInput {
                    Button("Pair with next field", systemImage: "rectangle.split.2x1.fill") { store.pairWithNext(id) }
                }
            }
        }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = id }
    }

    private func drop(_ items: [String], at slot: Int) -> Bool {
        target = nil
        guard canEdit, let payload = items.first, let item = FormDragItem(payload) else { return false }
        switch item {
        case .block(let id): store.move(id, toSlot: slot)
        case .palette(let kind): store.insert(kind, at: slot)
        }
        return true
    }
}

private struct QuickButton: View {
    let title: String
    let symbol: String
    var destructive = false
    let action: () -> Void

    init(_ title: String, _ symbol: String, destructive: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.destructive = destructive
        self.action = action
    }

    var body: some View {
        Button(role: destructive ? .destructive : nil, action: action) {
            Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(destructive ? WTheme.negative : Color(hex: 0x334155))
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct BlockDragging: ViewModifier {
    let enabled: Bool
    let payload: String
    let title: String
    let symbol: String

    func body(content: Content) -> some View {
        if enabled {
            content.draggable(payload) {
                Label(title, systemImage: symbol)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
            }
        } else {
            content
        }
    }
}

/// Every block a form can hold. Tap to insert; on iPad, drag onto the canvas.
struct FormPaletteView: View {
    let atLimit: Bool
    var draggable = false
    let pick: (FormBlockKind) -> Void

    var body: some View {
        List {
            if atLimit {
                Text("A form holds at most \(FormLimits.maxFields) blocks.").font(.footnote).foregroundStyle(WTheme.warning)
            }
            Section("Fields") { ForEach(FormBlockKind.fields) { row($0) } }
            Section("Layout") { ForEach(FormBlockKind.layout) { row($0) } }
        }
    }

    @ViewBuilder private func row(_ kind: FormBlockKind) -> some View {
        let button = Button { pick(kind) } label: {
            Label(kind.label, systemImage: kind.symbol).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        }
        .disabled(atLimit)
        .accessibilityHint("Adds a \(kind.label.lowercased()) block")
        if draggable && !atLimit {
            button.draggable(FormDragItem.palettePrefix + kind.rawValue) {
                Label(kind.label, systemImage: kind.symbol).padding(10).background(.regularMaterial, in: Capsule())
            }
        } else {
            button
        }
    }
}

/// The same blocks as a plain list with native reorder handles, for anyone who would rather not drag on the canvas.
struct FormOutlineList: View {
    @Bindable var store: FormEditorStore
    let canEdit: Bool
    var inspect: (String) -> Void
    var insert: (Int) -> Void
    @State private var pendingDelete: IndexSet?

    var body: some View {
        let pages = FormPaging.pageNumbers(store.fields)
        let issues = Dictionary(grouping: FormValidation.fieldIssues(store.fields), by: { $0.fieldID ?? "" })
        let move: ((IndexSet, Int) -> Void)? = canEdit ? { store.move(fromOffsets: $0, toOffset: $1) } : nil
        let delete: ((IndexSet) -> Void)? = canEdit ? { pendingDelete = $0 } : nil
        List {
            Section {
                ForEach(Array(store.fields.enumerated()), id: \.element.recordID) { index, field in
                    let kind = FormBlockKind(field: field)
                    Button { inspect(field.recordID) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: kind.symbol).frame(width: 28).foregroundStyle(WTheme.accentDeep).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(FormBuildCanvas.name(field) + (field.flag("required") ? " *" : "")).foregroundStyle(WTheme.ink)
                                Text(detail(field, page: pages[index])).font(.caption).foregroundStyle(WTheme.inkSecondary)
                                if let issue = issues[field.recordID]?.first {
                                    Label(issue.message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(WTheme.negative)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        if canEdit {
                            Button("Delete", role: .destructive) { pendingDelete = [index] }
                            Button("Duplicate") { store.duplicate(field.recordID) }.tint(WTheme.accent)
                        }
                    }
                    .contextMenu {
                        if canEdit {
                            Button("Insert above", systemImage: "arrow.up.to.line") { insert(index) }
                            Button("Insert below", systemImage: "arrow.down.to.line") { insert(index + 1) }
                            Button("Duplicate", systemImage: "plus.square.on.square") { store.duplicate(field.recordID) }
                            Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = [index] }
                        }
                    }
                    .accessibilityActions {
                        if canEdit {
                            if index > 0 { Button("Move up") { store.step(field.recordID, by: -1) } }
                            if index < store.fields.count - 1 { Button("Move down") { store.step(field.recordID, by: 1) } }
                        }
                    }
                }
                .onMove(perform: move)
                .onDelete(perform: delete)
                if canEdit {
                    Button("Add block", systemImage: "plus") { insert(store.fields.count) }
                        .disabled(store.fields.count >= FormLimits.maxFields)
                }
            } footer: {
                Text("\(store.fields.count) of \(FormLimits.maxFields) blocks. Drag the handles to reorder, or use Move up and Move down from VoiceOver actions.")
            }
        }
        .environment(\.editMode, .constant(canEdit ? .active : .inactive))
        .confirmationDialog("Delete \(pendingDelete?.count == 1 ? "this block" : "these blocks")?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let pendingDelete {
                    store.remove(Set(pendingDelete.compactMap { store.fields.indices.contains($0) ? store.fields[$0].recordID : nil }))
                }
                pendingDelete = nil
            }
        } message: {
            Text("Undo brings it back until you leave the form.")
        }
    }

    private func detail(_ field: WorkspaceDocument, page: Int) -> String {
        var parts = [FormBlockKind(field: field).label]
        if field.text("width") == "half" { parts.append("Half width") }
        if !field.text("map_to").isEmpty { parts.append("Fills \(field.text("map_to").workspaceLabel)") }
        if store.pageCount > 1 { parts.append("Page \(page)") }
        return parts.joined(separator: " · ")
    }
}

/// One block's settings. Every edit is an undoable step on the draft.
struct FormFieldInspector: View {
    @Bindable var store: FormEditorStore
    let fieldID: String
    var close: (() -> Void)?
    @State private var confirmDelete = false

    var body: some View {
        if let binding = store.fieldBinding(fieldID) {
            content(binding)
        } else {
            ContentUnavailableView("Block removed", systemImage: "square.dashed",
                                   description: Text("Select another block on the canvas."))
        }
    }

    private func content(_ field: Binding<WorkspaceDocument>) -> some View {
        let kind = FormBlockKind(field: field.wrappedValue)
        let others = store.fields.filter { $0.recordID != fieldID }
        let issues = FormValidation.fieldIssues(store.fields).filter { $0.fieldID == fieldID }
        return Form {
            if !issues.isEmpty {
                Section {
                    ForEach(issues) { Label($0.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
                }
            }
            Section {
                Picker("Kind", selection: Binding(get: { kind }, set: { field.wrappedValue = FormCatalog.retype(field.wrappedValue, to: $0, others: others) })) {
                    Section("Fields") { ForEach(FormBlockKind.fields) { Label($0.label, systemImage: $0.symbol).tag($0) } }
                    Section("Layout") { ForEach(FormBlockKind.layout) { Label($0.label, systemImage: $0.symbol).tag($0) } }
                }
                if kind != .divider {
                    text(field, "label", kind == .pageBreak ? "Page title" : kind == .heading ? "Heading" : "Label",
                         prompt: kind == .pageBreak ? "Optional" : kind.defaultLabel, limit: FormLimits.maxLabel)
                }
                if kind == .paragraph || kind == .hidden {
                    text(field, "value", kind == .paragraph ? "Text" : "Submitted value", long: kind == .paragraph, limit: FormLimits.maxText)
                }
            } footer: {
                if kind == .hidden {
                    Text("Sent with every submission and never shown. A personalized link can fill it per contact.")
                } else if kind == .pageBreak {
                    Text("Starts a new page here. In focus mode, page breaks only group questions for analytics.")
                }
            }
            if kind.isVisibleInput {
                Section("Input") {
                    Toggle("Required", isOn: flag(field, "required"))
                    if kind == .checkbox {
                        text(field, "placeholder", "Checkbox text", prompt: "I agree", limit: FormLimits.maxLabel)
                    } else if kind != .radio && kind != .checkboxes {
                        text(field, "placeholder", kind == .select ? "Prompt" : "Placeholder", prompt: "Optional", limit: FormLimits.maxLabel)
                    }
                    text(field, "help_text", "Help text", prompt: "Optional", limit: FormLimits.maxLabel)
                    Picker("Width", selection: Binding(get: { field.wrappedValue.text("width") == "half" ? "half" : "full" },
                                                       set: { field.wrappedValue["width"] = $0 == "half" ? .string("half") : nil })) {
                        Text("Full").tag("full")
                        Text("Half").tag("half")
                    }
                    .pickerStyle(.segmented)
                    if kind == .textarea {
                        Stepper("Rows: \(field.wrappedValue.int("rows", 4))", value: Binding(
                            get: { field.wrappedValue.int("rows", 4) },
                            set: { field.wrappedValue["rows"] = .integer($0) }
                        ), in: 1...20)
                    }
                }
            }
            if kind.hasOptions {
                FormOptionsEditor(options: Binding(get: { field.wrappedValue.strings("options") },
                                                   set: { field.wrappedValue["options"] = .strings($0) }))
            }
            if kind.isInput {
                Section {
                    if kind == .email {
                        LabeledContent("Fills", value: "Email")
                    } else {
                        Picker("Fills", selection: Binding(get: { field.wrappedValue.text("map_to") },
                                                          set: { field.wrappedValue["map_to"] = $0.isEmpty ? nil : .string($0) })) {
                            ForEach(FormCatalog.contactColumns, id: \.0) { value, label in
                                let taken = !value.isEmpty && others.contains { $0.text("map_to") == value || (value == "email" && $0.text("type") == "email") }
                                Text(taken ? "\(label) (used)" : label).tag(value)
                            }
                        }
                    }
                } header: {
                    Text("Contact")
                } footer: {
                    Text(kind == .email ? "The email field creates or updates the contact."
                         : "Unmapped answers are saved as a custom field named after the label. Each contact column takes one field.")
                }
            }
            if kind != .pageBreak, store.pageCount > 1 || kind.isInput {
                Section {
                    let page = FormPaging.pageNumbers(store.fields)[store.fields.firstIndex { $0.recordID == fieldID } ?? 0]
                    Picker("Page", selection: Binding(get: { page }, set: { store.move(fieldID, toPage: $0) })) {
                        ForEach(1...(store.pageCount + 1), id: \.self) { number in
                            Text(number > store.pageCount ? "New page" : "Page \(number)").tag(number)
                        }
                    }
                } footer: {
                    Text("Moves the block to the end of that page.")
                }
            }
            Section {
                LabeledContent("Field ID") {
                    Text(fieldID).font(.footnote.monospaced()).textSelection(.enabled)
                }
                Button("Duplicate", systemImage: "plus.square.on.square") { store.duplicate(fieldID) }
                    .disabled(store.fields.count >= FormLimits.maxFields)
                Button("Delete block", systemImage: "trash", role: .destructive) { confirmDelete = true }
            } footer: {
                Text("Submissions key answers by this ID, so it stays the same when you rename the field.")
            }
        }
        .navigationTitle(kind.label)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let close { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
        }
        .confirmationDialog("Delete \(FormBuildCanvas.name(field.wrappedValue))?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                store.remove([fieldID])
                close?()
            }
        } message: {
            Text("Undo brings it back until you leave the form.")
        }
    }

    private func flag(_ field: Binding<WorkspaceDocument>, _ key: String) -> Binding<Bool> {
        Binding(get: { field.wrappedValue.flag(key) }, set: { field.wrappedValue[key] = .bool($0) })
    }

    /// An optional text value; clearing it removes the key instead of saving an empty string.
    private func text(_ field: Binding<WorkspaceDocument>, _ key: String, _ title: String, prompt: String = "",
                      long: Bool = false, limit: Int) -> some View {
        let value = Binding<String>(get: { field.wrappedValue.text(key) }, set: {
            field.wrappedValue[key] = $0.isEmpty && key != "label" ? nil : .string($0)
        })
        let over = FormValidation.bytes(value.wrappedValue) > limit
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                if !value.wrappedValue.isEmpty && key != "label" {
                    Button("Clear \(title)", systemImage: "xmark.circle.fill") { value.wrappedValue = "" }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                }
            }
            TextField(title, text: value, prompt: Text(prompt), axis: .vertical)
                .lineLimit(long ? 3...12 : 1...4)
            if over {
                Text("At most \(limit) characters.").font(.caption).foregroundStyle(WTheme.negative)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Options for a dropdown, radio or checkbox group: rename in place, reorder, add and remove.
struct FormOptionsEditor: View {
    @Binding var options: [String]
    @State private var draft = ""
    @FocusState private var adding: Bool

    var body: some View {
        Section {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                HStack {
                    TextField("Option \(index + 1)", text: Binding(
                        get: { options.indices.contains(index) ? options[index] : "" },
                        set: { if options.indices.contains(index) { options[index] = $0 } }
                    ))
                    if duplicate(option, at: index) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                            .accessibilityLabel("Repeats another option")
                    }
                }
            }
            .onMove { options.move(fromOffsets: $0, toOffset: $1) }
            .onDelete { options.remove(atOffsets: $0) }
            HStack {
                TextField("Add option", text: $draft)
                    .focused($adding)
                    .submitLabel(.next)
                    .onSubmit(add)
                Button("Add", action: add).buttonStyle(.borderless)
                    .disabled(draft.trimmedField.isEmpty || options.count >= FormLimits.maxOptions)
            }
        } header: {
            HStack {
                Text("Options")
                Spacer()
                EditButton().font(.caption)
            }
        } footer: {
            Text("\(options.count) of \(FormLimits.maxOptions). Paste several lines to add one option per line.")
        }
    }

    private func duplicate(_ option: String, at index: Int) -> Bool {
        let value = option.trimmedField
        return options.enumerated().contains { $0.offset != index && $0.element.trimmedField == value }
    }

    private func add() {
        for part in draft.components(separatedBy: .newlines).map(\.trimmedField) where !part.isEmpty {
            guard options.count < FormLimits.maxOptions, !options.contains(part) else { continue }
            options.append(part)
        }
        draft = ""
        adding = true
    }
}

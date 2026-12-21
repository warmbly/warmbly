import SwiftUI

/// Edits a draft item in isolation so Cancel leaves the parent document intact.
struct OrderedFields<Editor: View>: View {
    private struct Draft: Identifiable {
        let id = UUID()
        let offset: Int?
        /// The row as it was when opened, to find it again if the list moved meanwhile.
        let original: WorkspaceDocument?
        var data: WorkspaceDocument
    }

    let noun: String
    @Binding var rows: [WorkspaceDocument]
    var initial: () -> WorkspaceDocument
    var title: (WorkspaceDocument) -> String
    var limit: Int
    var validate: (WorkspaceDocument) -> Bool
    var editor: (Binding<WorkspaceDocument>) -> Editor
    @State private var draft: Draft?

    init(_ noun: String, rows: Binding<[WorkspaceDocument]>, limit: Int = .max,
         initial: @escaping () -> WorkspaceDocument = { [:] },
         title: @escaping (WorkspaceDocument) -> String = { $0.displayTitle },
         validate: @escaping (WorkspaceDocument) -> Bool = { _ in true },
         @ViewBuilder editor: @escaping (Binding<WorkspaceDocument>) -> Editor) {
        self.noun = noun
        _rows = rows
        self.limit = limit
        self.initial = initial
        self.title = title
        self.validate = validate
        self.editor = editor
    }

    /// Rows keep their id where they have one, so a move or removal does not swap their state.
    private var keyed: [WorkspaceKeyedRow] { WorkspaceKeyedRow.key(rows) }

    var body: some View {
        ForEach(keyed) { item in
            let i = item.index, row = item.row
            HStack(spacing: 10) {
                Text("\(i + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button {
                    draft = Draft(offset: i, original: row, data: row)
                } label: {
                    Text(title(row).isEmpty ? noun.workspaceLabel : title(row))
                        .foregroundStyle(WTheme.ink)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                Menu {
                    Button("Edit", systemImage: "pencil") { draft = Draft(offset: i, original: row, data: row) }
                    if i > 0 { Button("Move up", systemImage: "arrow.up") { rows.swapAt(i, i - 1) } }
                    if i + 1 < rows.count { Button("Move down", systemImage: "arrow.down") { rows.swapAt(i, i + 1) } }
                    Button("Remove", systemImage: "trash", role: .destructive) { rows.remove(at: i) }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Options for \(noun) \(i + 1)")
            }
        }
        .onMove { rows.move(fromOffsets: $0, toOffset: $1) }
        Button("Add \(noun)", systemImage: "plus") { draft = Draft(offset: nil, original: nil, data: initial()) }
        .disabled(rows.count >= limit)
        .sheet(item: $draft) { item in
            OrderedFieldEditor(title: noun.workspaceLabel, data: item.data, validate: validate, editor: editor) { updated in
                guard let original = item.original else { if rows.count < limit { rows.append(updated) }; return }
                // Edit the row that was opened; one removed meanwhile stays removed.
                if let index = item.offset, rows.indices.contains(index), rows[index] == original { rows[index] = updated }
                else if let index = rows.firstIndex(of: original) { rows[index] = updated }
            }
        }
    }
}

private struct OrderedFieldEditor<Editor: View>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    @State var data: WorkspaceDocument
    let validate: (WorkspaceDocument) -> Bool
    let editor: (Binding<WorkspaceDocument>) -> Editor
    let save: (WorkspaceDocument) -> Void

    var body: some View {
        NavigationStack {
            Form { editor($data) }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { save(data); dismiss() }.disabled(!validate(data))
                    }
                }
        }
    }
}

struct WorkspacePairs: View {
    @Binding var values: [WorkspaceDocument]
    var noun = "field"
    var body: some View {
        OrderedFields(noun, rows: $values, title: { $0.text("key") + " · " + $0.text("value") },
                      validate: { !$0.text("key").trimmedField.isEmpty }) { pair in
            WorkspaceFields(data: pair, fields: [.init("key", "Name", required: true), .init("value", "Value", .long)])
        }
    }
}

struct WorkspaceFacts: View {
    let record: WorkspaceDocument
    let keys: [String]
    var body: some View {
        ForEach(keys, id: \.self) { key in
            let value = record.text(key, record.strings(key).joined(separator: ", "))
            if !value.isEmpty {
                LabeledContent(key.workspaceLabel) {
                    Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
            }
        }
    }
}

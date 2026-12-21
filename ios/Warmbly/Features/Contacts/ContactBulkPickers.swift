import SwiftUI

/// One row a bulk picker offers: a label (with its colour) or a campaign.
struct ContactBulkOption: Identifiable, Hashable {
    let id: String
    let title: String
    var color: Color?
}

/// A searchable multi-select page; picking an item here clears it from the opposite list.
struct ContactBulkChoiceList: View {
    let title: String
    let options: [ContactBulkOption]
    @Binding var selection: Set<String>
    @Binding var counterpart: Set<String>
    /// Shown under an item the opposite list holds, e.g. "Being removed".
    let counterpartNote: String
    var footer: String?
    @State private var search = ""

    private var shown: [ContactBulkOption] {
        let term = search.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return options }
        return options.filter { $0.title.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        List {
            Section {
                if shown.isEmpty {
                    Text(options.isEmpty ? "Nothing to pick yet." : "No matches for “\(search)”.").foregroundStyle(.secondary)
                }
                ForEach(shown) { option in
                    Button {
                        if selection.contains(option.id) {
                            selection.remove(option.id)
                        } else {
                            selection.insert(option.id)
                            counterpart.remove(option.id)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            if let color = option.color {
                                Circle().fill(color).frame(width: 10, height: 10).frame(width: 18)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title).foregroundStyle(WTheme.ink).lineLimit(2)
                                if counterpart.contains(option.id) {
                                    Text("\(counterpartNote). Picking it here cancels that.").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            ContactCheckCircle(on: selection.contains(option.id), size: 22)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection.contains(option.id) ? .isSelected : [])
                }
            } footer: {
                if let footer { Text(footer) }
            }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search")
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !selection.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button("Clear") { selection.removeAll() }
                }
            }
        }
    }
}

/// Picks one custom-field name from the workspace's known fields, or a typed one.
struct ContactFieldNamePicker: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let title: String
    @Binding var name: String
    let fieldNames: ContactFieldNames
    /// A new name is allowed (set and rename-to); otherwise a typed name is offered as one the list may not show.
    let allowCreate: Bool
    @State private var search = ""

    private var typed: String { ContactFieldName.normalized(search) }

    private var shown: [String] {
        guard !typed.isEmpty else { return fieldNames.names }
        return fieldNames.names.filter { $0.localizedCaseInsensitiveContains(typed) }
    }

    var body: some View {
        List {
            if !typed.isEmpty, !fieldNames.names.contains(typed) {
                Section {
                    if let problem = ContactFieldName.problem(typed) {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                    } else {
                        Button {
                            choose(typed)
                        } label: {
                            Label(allowCreate ? "Use new field “\(typed)”" : "Use “\(typed)”", systemImage: allowCreate ? "plus.circle" : "text.cursor")
                                .frame(minHeight: 44, alignment: .leading)
                        }
                    }
                } footer: {
                    Text(allowCreate
                         ? "Field names match exactly, including capitals. \(ContactFieldName.rules)"
                         : "Not in the list of your most used fields. Contacts without this field are left alone.")
                }
            }
            Section {
                if fieldNames.loading && fieldNames.names.isEmpty {
                    HStack { ProgressView(); Text("Loading fields…").foregroundStyle(.secondary) }
                } else if let issue = fieldNames.issue {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(issue).foregroundStyle(.secondary)
                        Button("Try again") { Task { await fieldNames.load(env.session) } }
                            .frame(minHeight: 44)
                    }
                } else if shown.isEmpty {
                    Text(fieldNames.names.isEmpty ? "Your contacts have no custom fields yet." : "No fields match.")
                        .foregroundStyle(.secondary)
                }
                ForEach(shown, id: \.self) { field in
                    Button {
                        choose(field)
                    } label: {
                        HStack {
                            Text(field).foregroundStyle(WTheme.ink)
                            Spacer()
                            if field == name { Image(systemName: "checkmark").foregroundStyle(WTheme.accent) }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("Your fields")
            } footer: {
                if !fieldNames.names.isEmpty { Text("Your most used fields, up to 200. Type to use one not listed.") }
            }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: allowCreate ? "Search or type a new field" : "Search or type a field")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { if !fieldNames.loaded { await fieldNames.load(env.session) } }
    }

    private func choose(_ field: String) {
        name = field
        dismiss()
    }
}

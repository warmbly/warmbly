import SwiftUI

/// Native screens reachable from the contacts header's More menu.
enum ContactsTool: String, Identifiable {
    case layout, data, labels, segments, suppressions
    var id: String { rawValue }
}

/// The header's More menu: layout, import and export, labels, segments and suppressions, each in a sheet.
struct ContactsToolsMenu: View {
    @Environment(AppEnvironment.self) private var env
    let customized: Bool
    /// Exports the list as it stands; nil when the member can't export.
    var onExport: (() -> Void)? = nil
    let open: (ContactsTool) -> Void

    var body: some View {
        Menu {
            Button("Row layout", systemImage: "rectangle.grid.1x2") { open(.layout) }
            if let onExport {
                Button("Export this list", systemImage: "square.and.arrow.up", action: onExport)
            }
            Section {
                Button(env.session.can(.manageContacts) ? "Import and export" : "Export", systemImage: "square.and.arrow.down.on.square") { open(.data) }
                Button("Labels", systemImage: "tag") { open(.labels) }
                Button("Segments", systemImage: "line.3.horizontal.decrease.circle") { open(.segments) }
                Button("Suppression list", systemImage: "hand.raised") { open(.suppressions) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(customized ? WTheme.accent : WTheme.ink)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel("More contact tools")
    }
}

/// Row details and their order, saved as the dashboard's per-member column layout; Save never touches the saved sort.
struct ContactRowLayoutSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let store: ContactsStore

    @State private var chosen: [ContactRowDetail]
    @State private var saving = false
    @State private var confirmReset = false
    @State private var errorMessage: String?

    init(store: ContactsStore) {
        self.store = store
        _chosen = State(initialValue: store.rowDetails ?? ContactRowDetail.defaults)
    }

    private var available: [ContactRowDetail] {
        let all = ContactRowDetail.builtins + store.customFieldKeys.map(ContactRowDetail.custom)
        return all.filter { !chosen.contains($0) }
    }

    private var changed: Bool { chosen != (store.rowDetails ?? ContactRowDetail.defaults) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if chosen.isEmpty {
                        Text("Rows show the name and address only.")
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                    ForEach(chosen) { detail in
                        Label(detail.label, systemImage: detail.symbol)
                            .foregroundStyle(WTheme.ink)
                    }
                    .onMove { chosen.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { chosen.remove(atOffsets: $0) }
                } header: {
                    Text("Shown under the name")
                } footer: {
                    Text("Drag to reorder. The same layout is used for the contacts table on the dashboard.")
                }

                if !available.isEmpty {
                    Section("Add a detail") {
                        ForEach(available) { detail in
                            Button {
                                withAnimation(.snappy) { chosen.append(detail) }
                            } label: {
                                HStack {
                                    Label(detail.label, systemImage: detail.symbol).foregroundStyle(WTheme.ink)
                                    Spacer()
                                    Image(systemName: "plus.circle.fill").foregroundStyle(WTheme.accent)
                                }
                            }
                        }
                    }
                }

                if store.viewCustomized {
                    Section {
                        Button("Reset to default", role: .destructive) { confirmReset = true }
                    } footer: {
                        Text("Clears your saved row layout and sort in this workspace.")
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Row layout")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Save") { Task { await save() } }
                            .fontWeight(.semibold)
                            .disabled(!changed)
                    }
                }
            }
            .confirmationDialog("Reset contacts to the default layout?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Reset", role: .destructive) { Task { await reset() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your saved columns and sort for this workspace are removed. Teammates keep their own.")
            }
            .alert("Couldn't save the layout", isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorMessage ?? "") }
        }
        .presentationDragIndicator(.visible)
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            try await store.saveRowDetails(env.api, chosen)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func reset() async {
        saving = true
        defer { saving = false }
        do {
            try await store.resetView(env.api)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// The values a customised row shows under the name, in the saved order.
struct ContactRowDetailsLine: View {
    let contact: Contact
    let details: [ContactRowDetail]

    var body: some View {
        let values = details.compactMap { $0.value(contact) }
        if !values.isEmpty {
            Text(values.joined(separator: " · "))
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkTertiary)
                .lineLimit(2)
        }
    }
}

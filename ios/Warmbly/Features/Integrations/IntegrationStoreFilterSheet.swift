import SwiftUI

/// Sort and filters for the Integrations directory; changes apply as they are made.
struct IntegrationStoreFilterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var filters: IntegrationStoreFilters
    let searching: Bool
    let categories: [String]
    /// The screen's own scope (community only), which a reset keeps and the sheet does not offer.
    let fixedKind: IntegrationStoreFilters.Kind?
    /// Whether the workspace's connections were read, so a connected filter means something.
    let statusKnown: Bool

    private var sort: Binding<IntegrationStoreFilters.Sort> {
        Binding(get: { filters.effectiveSort(searching: searching) }, set: { filters.sort = $0 })
    }

    private var sorts: [IntegrationStoreFilters.Sort] {
        IntegrationStoreFilters.Sort.allCases.filter { $0 != .relevance || searching }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Sort by", selection: sort) {
                        ForEach(sorts) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Sort by")
                } footer: {
                    Text("Official integrations rank by how many workspaces on this server use them; community apps by their installs.")
                }

                if fixedKind == nil {
                    Section("Made by") {
                        Picker("Made by", selection: $filters.kind) {
                            ForEach(IntegrationStoreFilters.Kind.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section {
                    Picker("Status", selection: $filters.status) {
                        ForEach(IntegrationStoreFilters.Status.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Status")
                } footer: {
                    if !statusKnown {
                        Text("This workspace's connections couldn't be read, so official integrations may show as available.")
                    } else {
                        Text("Connected means this workspace has a connection, or a member approved the community app.")
                    }
                }

                if !categories.isEmpty {
                    Section("Categories") {
                        ForEach(categories, id: \.self) { key in
                            check(IntegrationProviders.categoryName(key), on: filters.categories.contains(key)) {
                                if filters.categories.contains(key) { filters.categories.remove(key) } else { filters.categories.insert(key) }
                            }
                        }
                    }
                }

                if fixedKind != .community {
                    Section("How it connects") {
                        ForEach(IntegrationStoreFilters.Method.allCases) { method in
                            check(method.title, on: filters.methods.contains(method)) {
                                if filters.methods.contains(method) { filters.methods.remove(method) } else { filters.methods.insert(method) }
                            }
                        }
                    }
                }

                Section {
                    Toggle("Featured apps only", isOn: $filters.featured)
                    if fixedKind != .community {
                        Toggle("Hide coming soon", isOn: $filters.hideComingSoon)
                    }
                }
            }
            .navigationTitle("Sort and filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Reset") { filters = filters.reset(keeping: fixedKind) }
                        .disabled(filters == filters.reset(keeping: fixedKind))
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func check(_ title: String, on: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack {
                Text(title).foregroundStyle(WTheme.ink)
                Spacer()
                if on { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep) }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

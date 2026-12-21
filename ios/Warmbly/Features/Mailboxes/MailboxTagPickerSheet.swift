import SwiftUI

/// Searchable multi-select over the member's mailbox tag definitions
/// (session `user.tags`, Go Group on the wire): colored dot + title rows
/// with trailing check circles, and a create row that POSTs /tags when the
/// search names a tag that doesn't exist yet. Apply hands the picked ids to
/// the caller: the detail screen PATCHes one row's full tag set, the list
/// screen turns them into a bulk add or remove.
struct MailboxTagPickerSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    var title: String = "Tags"
    var confirmLabel: String = "Apply"
    /// True for bulk add/remove, where applying nothing is meaningless.
    var requiresSelection: Bool = false
    var initialSelection: [String] = []
    var onApply: ([String]) async -> Void

    @State private var query = ""
    @State private var selected: Set<String> = []
    @State private var seeded = false
    @State private var creating = false
    @State private var applying = false
    @State private var errorMessage: String?
    @State private var togglePulse = 0

    /// Colors cycled onto newly created tags.
    private static let palette = [
        "#0ea5e9", "#10b981", "#8b5cf6", "#f59e0b",
        "#f43f5e", "#64748b", "#ec4899", "#14b8a6",
    ]

    /// The session's tag registry, in position order.
    private var options: [UserGroup] {
        (env.session.user?.tags ?? []).sorted { ($0.position ?? 0) < ($1.position ?? 0) }
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var filtered: [UserGroup] {
        let q = trimmedQuery.lowercased()
        guard !q.isEmpty else { return options }
        return options.filter { ($0.name ?? "").lowercased().contains(q) }
    }

    /// True when the query is empty or names an existing tag exactly;
    /// otherwise the "Create" row shows.
    private var queryMatchesExisting: Bool {
        let q = trimmedQuery.lowercased()
        guard !q.isEmpty else { return true }
        return options.contains { ($0.name ?? "").lowercased() == q }
    }

    /// Creating a tag takes Manage mailboxes as an action, outside a restricted scope.
    private var canCreate: Bool { GroupRegistry.canWrite("tags", session: env.session) }

    /// Ids still in the registry, or nil while it is unread, when nothing is pruned on a guess.
    private var liveIDs: Set<String>? {
        env.session.workspaceGroupsLoaded ? Set(options.map(\.id)) : nil
    }

    /// Why the create row cannot run, from the same limits the server holds.
    private var createLimit: String? {
        if !GroupRegistry.validTitle(trimmedQuery) {
            return "Tag names are limited to \(GroupRegistry.maxTitleBytes) characters (emoji and accents count more)."
        }
        if options.count >= GroupRegistry.maxEntries {
            return "This workspace has \(GroupRegistry.maxEntries) tags, the most it can hold. Delete one to add another."
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .searchable(
                    text: $query,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Search or create tags"
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            // A tag removed while the sheet was open is never sent, so nothing is retargeted.
                            let picked = liveIDs.map { selected.intersection($0) } ?? selected
                            guard !(requiresSelection && picked.isEmpty) else {
                                selected = picked
                                errorMessage = "The tags you picked were removed by someone else. Pick another."
                                return
                            }
                            Task {
                                applying = true
                                await onApply(Array(picked))
                                applying = false
                                dismiss()
                            }
                        } label: {
                            if applying {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(selected.isEmpty ? confirmLabel : "\(confirmLabel) (\(selected.count))")
                            }
                        }
                        .fontWeight(.medium)
                        .foregroundStyle(WTheme.ink)
                        .disabled(applying || (requiresSelection && selected.isEmpty))
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(WTheme.canvas)
        .sensoryFeedback(.selection, trigger: togglePulse)
        .task {
            guard !seeded else { return }
            seeded = true
            selected = Set(initialSelection)
        }
        // A teammate deleted a picked tag: it comes off the selection, and the sheet says why.
        .onChange(of: liveIDs) { _, live in
            guard let live, !applying else { return }
            let kept = selected.intersection(live)
            guard kept.count != selected.count else { return }
            selected = kept
            errorMessage = "A tag you picked was removed by someone else."
        }
        // Another member or workspace: nothing chosen here applies there.
        .onChange(of: env.session.workspaceOwner) { _, _ in
            if !applying { dismiss() }
        }
    }

    // MARK: Rows

    @ViewBuilder
    private var content: some View {
        if options.isEmpty, trimmedQuery.isEmpty {
            EmptyStateView(
                title: "No tags yet",
                message: canCreate
                    ? "Search for a name above to create your first tag."
                    : "Someone who manages mailboxes can create tags for this workspace."
            )
        } else {
            List {
                if !queryMatchesExisting, canCreate {
                    createRow
                }
                if filtered.isEmpty, !trimmedQuery.isEmpty, !canCreate {
                    Text("No tags match.")
                        .font(.system(size: 14))
                        .foregroundStyle(WTheme.inkSecondary)
                        .listRowBackground(WTheme.canvas)
                }
                ForEach(filtered) { tag in
                    row(tag)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.negative)
                        .listRowBackground(WTheme.canvas)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(WTheme.canvas)
            .scrollDismissesKeyboard(.immediately)
        }
    }

    private func row(_ tag: UserGroup) -> some View {
        let isPicked = selected.contains(tag.id)
        return Button {
            togglePulse += 1
            withAnimation(.snappy) {
                if isPicked { selected.remove(tag.id) } else { selected.insert(tag.id) }
            }
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(Color(uniboxHex: tag.color) ?? WTheme.accent)
                    .frame(width: 9, height: 9)
                Text(tag.name ?? "Tag")
                    .font(.system(size: 15, weight: isPicked ? .medium : .regular))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isPicked ? WTheme.ink : WTheme.raised)
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isPicked ? Color.clear : WTheme.hairlineStrong, lineWidth: 1)
                    if isPicked {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(WTheme.inkInverse)
                            .transition(.scale(scale: 0.5).combined(with: .opacity))
                    }
                }
                .frame(width: 20, height: 20)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isPicked ? WTheme.fill : WTheme.canvas)
        .listRowSeparatorTint(WTheme.hairline)
    }

    private var createRow: some View {
        Button {
            Task { await createAndSelect() }
        } label: {
            HStack(spacing: 10) {
                if creating {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WTheme.inkInverse)
                        .frame(width: 20, height: 20)
                        .background(WTheme.ink, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Create \"\(trimmedQuery)\"")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(createLimit == nil ? WTheme.ink : WTheme.inkTertiary)
                        .lineLimit(1)
                    if let createLimit {
                        Text(createLimit)
                            .font(.system(size: 12))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
            .padding(.vertical, 5)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(creating || createLimit != nil)
        .listRowBackground(WTheme.canvas)
    }

    /// POST /tags {title, color} with the next palette color, refresh the
    /// session registry, then select the new tag immediately (mirrors the
    /// unibox label picker's create flow).
    private func createAndSelect() async {
        let title = trimmedQuery
        guard !title.isEmpty, !creating, canCreate, createLimit == nil,
              let owner = env.session.workspaceOwner else { return }
        creating = true
        defer { creating = false }
        do {
            let color = Self.palette[(env.session.user?.tags?.count ?? 0) % Self.palette.count]
            // Bound to the member and workspace it was asked in; a switch meanwhile refuses it before it is sent.
            let created: UserGroup = try await WorkspaceContext.$owner.withValue(owner) {
                try await env.api.post("tags", body: ["title": title, "color": color])
            }
            await env.session.refreshUser()
            guard env.session.workspaceOwner == owner else { return }
            togglePulse += 1
            withAnimation(.snappy) {
                query = ""
                selected.insert(created.id)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

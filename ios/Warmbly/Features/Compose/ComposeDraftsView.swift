import SwiftUI

/// Autosaved compose drafts (`GET /v1/unibox/drafts`): tap to resume a draft
/// in the composer, swipe to delete. Pushed from the unibox drawer.
struct ComposeDraftsView: View {
    @Environment(AppEnvironment.self) private var env

    /// Opens the tapped draft in the compose sheet (owned by the unibox root).
    var onOpen: (ComposeDraft) -> Void
    /// Bumped by the owner when a compose window closes, so the list is read again in place.
    var reloadToken: Int = 0

    @State private var store = ComposeDraftsStore()
    @State private var pendingDelete: ComposeDraft?

    /// Drafts are not on a restricted member's routes.
    private var allowed: Bool { !env.session.restricted && env.session.can(.accessUnibox) }
    /// Deleting and writing held edits are server writes, off while a partner pauses the workspace.
    private var writable: Bool { allowed && env.session.canAct(.accessUnibox) }

    var body: some View {
        Group {
            if !allowed {
                EmptyStateView(title: "Drafts unavailable", message: "Your access to this workspace doesn't include composing email.")
            } else if store.isLoading, !store.hasLoaded {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = store.errorMessage {
                EmptyStateView(title: "Couldn't load drafts", message: error)
            } else if store.drafts.isEmpty {
                EmptyStateView(
                    title: "No drafts",
                    message: store.staleNotice ?? "Emails you start composing are saved here automatically."
                )
            } else {
                List {
                    ForEach(store.drafts) { draft in
                        Button {
                            onOpen(draft)
                        } label: {
                            row(draft)
                        }
                        .buttonStyle(.plain)
                        .disabled(store.deleting.contains(draft.id))
                        .listRowBackground(WTheme.canvas)
                        .listRowSeparatorTint(WTheme.hairline)
                        .swipeActions(edge: .trailing) {
                            if writable, !store.deleting.contains(draft.id) {
                                Button(role: .destructive) {
                                    pendingDelete = draft
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(WTheme.canvas)
        .navigationTitle("Drafts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(WTheme.canvas, for: .navigationBar)
        .task(id: "\(env.session.shellIdentity)|\(allowed)|\(writable)|\(reloadToken)") { await load() }
        .refreshable { await load() }
        .onChange(of: allowed) {
            // Access lost: nothing read or held for this member stays on screen.
            if !allowed { store.reset() }
        }
        .confirmationDialog("Delete this draft?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible, presenting: pendingDelete) { draft in
            Button("Delete draft", role: .destructive) {
                Task {
                    await store.delete(env.api, id: draft.id, gate: writeGate()) { code in
                        env.session.notePartnerRefusal(code, in: store.owner?.orgID)
                    }
                }
            }
        } message: { _ in
            Text("It's removed from Drafts on every device, including any edits kept on this one.")
        }
        .safeAreaInset(edge: .bottom) {
            if allowed, !writable {
                Text(ComposePause.draftsNotice(env.session))
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            } else if let message = store.deleteError {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(WTheme.negative)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
                    .onTapGesture { store.deleteError = nil }
            } else if allowed, let notice = store.staleNotice, !store.drafts.isEmpty {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            }
        }
    }

    private func load() async {
        await store.load(env.api, owner: allowed ? env.session.workspaceOwner : nil, writable: writable, gate: writeGate()) { code in
            env.session.notePartnerRefusal(code, in: store.owner?.orgID)
        }
    }

    /// Rechecked before every held write and delete: same member, sign-in, server and workspace, still allowed to write.
    private func writeGate() -> ComposeDraftOutbox.Gate {
        { [env, store] in
            guard let owner = store.owner, let identity = store.identity, let origin = store.origin,
                  owner == env.session.workspaceOwner, origin == APIClient.originKey(),
                  !env.session.restricted, env.session.canAct(.accessUnibox) else { return false }
            let live = await env.api.identity
            return live == identity && owner == env.session.workspaceOwner && env.session.canAct(.accessUnibox)
        }
    }

    private func row(_ draft: ComposeDraft) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(recipientsLine(draft))
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if draft.updatedAt == nil {
                    Text("On this device")
                        .font(WFont.meta(11))
                        .foregroundStyle(WTheme.inkTertiary)
                } else {
                    Text(UniboxFormat.listTime(draft.updatedAt))
                        .font(WFont.meta(11))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkTertiary)
                }
            }
            if let subject = draft.subject, !subject.isEmpty {
                Text(subject)
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
            }
            if let snippet = draft.body?.trimmingCharacters(in: .whitespacesAndNewlines), !snippet.isEmpty {
                Text(snippet)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func recipientsLine(_ draft: ComposeDraft) -> String {
        let recipients = (draft.to ?? []).map(UniboxAddress.display)
        guard !recipients.isEmpty else { return "No recipient" }
        return recipients.joined(separator: ", ")
    }
}

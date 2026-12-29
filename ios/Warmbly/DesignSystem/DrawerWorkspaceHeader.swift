import SwiftUI

/// Every drawer's top: the workspace you are in, and a menu to switch it.
/// During a client view it carries the client's brand as the view already read and sanitised it.
struct DrawerWorkspaceHeader: View {
    let topInset: CGFloat

    @Environment(AppEnvironment.self) private var env
    @State private var showWorkspaces = false
    /// The workspace a switch from this header is opening; further choices wait for it.
    @State private var switchingID: String?
    @State private var pendingSwitch: Choice?
    @State private var errorMessage: String?

    private struct Choice: Identifiable, Equatable {
        let id: String
        let name: String
    }

    private var orgName: String { env.session.currentOrg?.name ?? "Workspace" }

    /// The preview's brand when one is shown; the real workspace otherwise. Nothing is fetched here.
    private var shownName: String {
        if let name = env.session.activeClientPreview?.brand?.name, !name.isEmpty { return name }
        return orgName
    }

    private var shownIcon: String? {
        if let icon = env.session.activeClientPreview?.brand?.iconURL, !icon.isEmpty { return icon }
        return env.session.currentOrg?.avatarURL
    }

    private var busy: Bool { switchingID != nil || env.session.isSwitchingOrganization }

    var body: some View {
        Menu {
            if env.session.activeClientPreview != nil, shownName != orgName {
                // The brand on show is the client's; the workspace it is stays named.
                Text("Client view of \(orgName)")
            }
            ForEach(env.session.memberships) { membership in
                let name = membership.organization?.name ?? "Workspace"
                Button {
                    choose(Choice(id: membership.organizationID, name: name))
                } label: {
                    if membership.organizationID == env.session.currentOrgID {
                        Label(name, systemImage: "checkmark")
                    } else if membership.organizationID == switchingID {
                        Label(name, systemImage: "hourglass")
                    } else {
                        Text(name)
                    }
                }
                .disabled(busy && membership.organizationID != env.session.currentOrgID)
            }
            Divider()
            Button {
                showWorkspaces = true
            } label: {
                Label("Manage workspaces", systemImage: "square.stack")
            }
            .disabled(busy)
        } label: {
            HStack(spacing: 10) {
                WAvatar(
                    name: shownName,
                    imageURL: shownIcon,
                    seed: env.session.currentOrgID ?? "org",
                    size: 30
                )
                Text(shownName)
                    .font(.system(size: 17, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Switch workspace")
        .padding(.horizontal, 12)
        .padding(.top, topInset + 8)
        .padding(.bottom, 2)
        .sheet(isPresented: $showWorkspaces) { MoreWorkspaceSwitcherSheet() }
        .confirmationDialog(
            pendingSwitch.map { "Switch to \($0.name)?" } ?? "",
            isPresented: Binding(get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } }),
            titleVisibility: .visible,
            presenting: pendingSwitch
        ) { choice in
            Button("Switch") { start(choice) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(switchMessage)
        }
        .alert(
            "Couldn't switch workspace",
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var accessibilityLabel: String {
        if env.session.activeClientPreview != nil, shownName != orgName {
            return "Workspace \(orgName), shown as \(shownName) in a client view"
        }
        return "Workspace \(orgName)"
    }

    /// What a switch closes: an open edit, a running job, or the client view.
    private var switchMessage: String {
        var parts: [String] = []
        if env.session.activeClientPreview != nil { parts.append("The client view ends.") }
        if !WorkspaceActivity.shared.idle { parts.append("You have an edit or job open here; it closes and unsaved changes are lost.") }
        parts.append("Pages open in this workspace close.")
        return parts.joined(separator: " ")
    }

    private func choose(_ choice: Choice) {
        // The workspace already open, or a second choice while one opens: nothing to do.
        guard !busy, choice.id != env.session.currentOrgID else { return }
        if env.session.activeClientPreview != nil || !WorkspaceActivity.shared.idle {
            pendingSwitch = choice
        } else {
            start(choice)
        }
    }

    private func start(_ choice: Choice) {
        pendingSwitch = nil
        guard !busy, choice.id != env.session.currentOrgID else { return }
        switchingID = choice.id
        Task {
            defer { if switchingID == choice.id { switchingID = nil } }
            do {
                try await env.session.switchOrganization(choice.id)
            } catch is CancellationError {
                return
            } catch {
                errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

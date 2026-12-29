import SwiftUI

/// Invitations to the signed-in account (`GET invitations`); accepting joins the workspace in place.
@MainActor
@Observable
final class PersonalInvitationsStore {
    private(set) var invitations: [PersonalInvitation] = []
    private(set) var loadedOnce = false
    private(set) var errorMessage: String?
    private(set) var acceptingID: String?
    private var loading = false

    var open: [PersonalInvitation] { invitations.filter { !$0.isExpired } }
    var expired: [PersonalInvitation] { invitations.filter(\.isExpired) }

    func load(_ api: APIClient) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let list: PersonalInvitationList = try await api.get("invitations")
            withAnimation(.snappy) { invitations = list.data }
            errorMessage = nil
            loadedOnce = true
        } catch {
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Joins the workspace, then reloads the account's memberships so it can be opened.
    func accept(_ invitation: PersonalInvitation, env: AppEnvironment) async throws {
        guard acceptingID == nil else { return }
        acceptingID = invitation.id
        defer { acceptingID = nil }
        let _: WorkspaceValue = try await env.api.post("invitations/accept", body: PersonalInvitationAcceptBody(invitationID: invitation.id))
        withAnimation(.snappy) { invitations.removeAll { $0.id == invitation.id } }
        await env.session.refreshMembership()
    }
}

struct PersonalInvitationsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var store = PersonalInvitationsStore()
    @State private var pendingAccept: PersonalInvitation?
    @State private var joined: PersonalInvitation?
    @State private var switching = false
    @State private var errorMessage: String?
    @State private var loadedFor: String?

    private var account: String { "\(env.session.user?.id ?? "")|\(APIClient.originKey())" }

    var body: some View {
        content
            .navigationTitle("Invitations")
            .surfaceTitleDisplayMode()
            // Another account or server lists its own invitations, never the last one's.
            .task(id: account) {
                if let loadedFor, loadedFor != account { store = PersonalInvitationsStore() }
                loadedFor = account
                await store.load(env.api)
            }
            .onChange(of: env.realtime.pulse(for: .me)) { Task { await store.load(env.api) } }
            .onChange(of: env.realtime.pulse(for: .team)) { Task { await store.load(env.api) } }
            .confirmationDialog(
                pendingAccept.map { "Join \($0.workspaceName)?" } ?? "",
                isPresented: Binding(get: { pendingAccept != nil }, set: { if !$0 { pendingAccept = nil } }),
                titleVisibility: .visible,
                presenting: pendingAccept
            ) { invitation in
                Button("Join workspace") { accept(invitation) }
                Button("Cancel", role: .cancel) {}
            } message: { invitation in
                Text(acceptMessage(invitation))
            }
            .alert(
                "Joined \(joined?.workspaceName ?? "the workspace")",
                isPresented: Binding(get: { joined != nil }, set: { if !$0 { joined = nil } }),
                presenting: joined
            ) { invitation in
                Button("Open it") { open(invitation) }
                Button("Stay here", role: .cancel) {}
            } message: { _ in
                Text("It is in your workspace list now. You can switch to it any time.")
            }
            .alert(
                "Couldn't join",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
    }

    @ViewBuilder
    private var content: some View {
        if !store.loadedOnce {
            if let message = store.errorMessage {
                ErrorStateView(title: "Couldn't load invitations", message: message) {
                    await store.load(env.api)
                }
            } else {
                SkeletonRows(rows: 3)
            }
        } else {
            SettingsPage(title: "Invitations") {
                if store.open.isEmpty {
                    CoverEmptyState(
                        symbol: "envelope.open",
                        color: SettingsPalette.invitations,
                        title: "No invitations",
                        message: "When a workspace invites \(env.session.user?.email ?? "your email"), it shows up here to join."
                    )
                } else {
                    SettingsSection(
                        "Waiting for you",
                        footer: "Joining adds the workspace to your list. Your current workspace stays as it is.",
                        dividerLeading: 70
                    ) {
                        ForEach(store.open) { invitation in
                            row(invitation)
                        }
                    }
                }
                if !store.expired.isEmpty {
                    SettingsSection("Expired", footer: "Ask the workspace to send a new invitation.", dividerLeading: 70) {
                        ForEach(store.expired) { invitation in
                            row(invitation)
                        }
                    }
                }
            }
            .refreshable { await store.load(env.api) }
        }
    }

    private func row(_ invitation: PersonalInvitation) -> some View {
        HStack(spacing: 12) {
            WAvatar(
                name: invitation.workspaceName,
                imageURL: invitation.organization?.avatarURL,
                seed: invitation.organizationID ?? invitation.id,
                size: 42
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(invitation.workspaceName)
                    .font(.system(size: 16))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                Text(detail(invitation))
                    .font(.system(size: 13))
                    .foregroundStyle(invitation.isExpired ? WTheme.negative : WTheme.inkSecondary)
                    .lineLimit(2)
                if let roles = invitation.roles, !roles.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(Array(roles.prefix(3).enumerated()), id: \.offset) { _, chip in
                            MoreRoleChipView(name: chip.name ?? "Role", color: MoreStyle.color(hex: chip.color) ?? WTheme.paused)
                        }
                    }
                    .padding(.top, 1)
                }
            }
            Spacer(minLength: 8)
            if !invitation.isExpired {
                if store.acceptingID == invitation.id {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Join") { pendingAccept = invitation }
                        .font(.system(size: 15, weight: .semibold))
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(WTheme.accent)
                        .disabled(store.acceptingID != nil || switching)
                        .accessibilityLabel("Join \(invitation.workspaceName)")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private func detail(_ invitation: PersonalInvitation) -> String {
        var parts: [String] = []
        if let inviter = invitation.invitedByUser {
            parts.append("From \(inviter.displayName)")
        }
        if invitation.isRestricted { parts.append("Shared items only") }
        if invitation.isExpired {
            parts.append("Expired")
        } else if let expires = invitation.expiresAt {
            parts.append("Expires \(WFormat.relative(expires))")
        }
        return parts.isEmpty ? "Invitation" : parts.joined(separator: " · ")
    }

    private func acceptMessage(_ invitation: PersonalInvitation) -> String {
        let scope = invitation.isRestricted
            ? "You will see only the campaigns and mailboxes it shares with you."
            : "You will get the roles it chose for you."
        return "\(scope) It joins with \(env.session.user?.email ?? "this account")."
    }

    private func accept(_ invitation: PersonalInvitation) {
        Task {
            do {
                try await store.accept(invitation, env: env)
                joined = invitation
            } catch {
                errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
                await store.load(env.api)
            }
        }
    }

    private func open(_ invitation: PersonalInvitation) {
        guard let orgID = invitation.organizationID, !switching else { return }
        switching = true
        Task {
            defer { switching = false }
            do {
                try await env.session.switchOrganization(orgID)
            } catch {
                errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

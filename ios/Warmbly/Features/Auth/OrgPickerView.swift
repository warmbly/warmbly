import SwiftUI

/// Shown when the session has no auto-resolvable workspace. Zero orgs renders
/// the workspace-creation onboarding directly; several render as a sky screen
/// (matching sign-in and onboarding) with the workspaces on a full-bleed white
/// sheet and a path into the same creation flow.
struct OrgPickerView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var busyOrgID: String?
    @State private var errorMessage: String?
    @State private var showCreate = false

    var body: some View {
        Group {
            if env.session.memberships.isEmpty {
                // First workspace: creating it IS the onboarding.
                WorkspaceCreateFlow(context: .gate)
            } else {
                picker
            }
        }
    }

    // MARK: - Picker (one or more workspaces)

    private var picker: some View {
        FlowScreen {
            FlowTopBar {
                FlowSkyPill(title: "Sign out") { Task { await env.session.logout() } }
            }
        } sky: {
            FlowSkyStage(icon: "person.2.fill", title: "Choose a workspace")
                .frame(maxWidth: .infinity, minHeight: 40, maxHeight: .infinity)
        } sheet: {
            sheet
        }
        .fullScreenCover(isPresented: $showCreate) {
            WorkspaceCreateFlow(context: .cover, onClose: { showCreate = false })
        }
    }

    private var sheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                Text("Welcome back")
                    .displayFont(32)
                    .foregroundStyle(WTheme.ink)
                Text("Pick up where your team left off, or start fresh.")
                    .font(.system(size: 15.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 30)
            .padding(.bottom, 18)

            FlowScroll {
                VStack(spacing: 0) {
                    ForEach(Array(env.session.memberships.enumerated()), id: \.element.id) { index, membership in
                        if let org = membership.organization {
                            workspaceRow(membership: membership, org: org)
                            if index < env.session.memberships.count - 1 {
                                Divider().padding(.leading, 58)
                            }
                        }
                    }
                }
            }

            footer
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flowSheetSurface()
    }

    private func workspaceRow(membership: OrganizationMember, org: Organization) -> some View {
        Button {
            Task { await select(org.id) }
        } label: {
            HStack(spacing: 13) {
                WAvatar(name: org.name, imageURL: org.avatarURL, seed: org.id, size: 45)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(org.name)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if membership.role == "owner" {
                            Image(systemName: "crown.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Tone.amber.color)
                        }
                    }
                    if let role = membership.role {
                        Text(role.capitalized)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if busyOrgID == org.id {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(busyOrgID != nil)
    }

    private var footer: some View {
        VStack(spacing: 12) {
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.negative)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
            }

            Button {
                showCreate = true
            } label: {
                Label("New workspace", systemImage: "plus")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(WTheme.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(WTheme.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 17))
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(busyOrgID != nil)
        }
        .modifier(FlowFooterPadding())
        .animation(.easeOut(duration: 0.2), value: errorMessage != nil)
    }

    private func select(_ orgID: String) async {
        busyOrgID = orgID
        errorMessage = nil
        do {
            try await env.session.selectOrganization(orgID)
        } catch {
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
        busyOrgID = nil
    }
}

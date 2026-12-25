import SwiftUI

struct RootView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch env.session.phase {
            case .launching:
                LaunchView()
            case .loggedOut:
                AuthFlowView()
            case .unreachable:
                UnreachableView()
            case .onboarding:
                OnboardingFlowView()
            case .selectOrg:
                OrgPickerView()
            case .ready:
                MainTabView()
                    // Rebuilt when the workspace, ownership, role, permissions or scope change, and only then.
                    .id(env.session.shellIdentity)
                    // A role, scope or grant change applies live: the shell re-gates on the new membership.
                    .onChange(of: env.realtime.pulse(for: .team)) {
                        Task { await refreshAccess(teamChanged: true) }
                    }
                    .onChange(of: scenePhase) { _, phase in
                        if phase == .active { Task { await refreshAccess(teamChanged: false) } }
                    }
                    // A held rebuild runs once the last open edit or action ends.
                    .onChange(of: WorkspaceActivity.shared.idle) { _, idle in
                        if idle { env.session.applyAccessReload() }
                    }
            }
        }
        .alert("Workspace", isPresented: Binding(
            get: { env.session.phase != .loggedOut && env.session.sessionNotice != nil },
            set: { if !$0 { env.session.sessionNotice = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(env.session.sessionNotice ?? "")
        }
        .animation(.easeInOut(duration: 0.2), value: env.session.phase)
        .alert("Invitation", isPresented: Binding(
            get: {
                (env.session.phase == .ready || env.session.phase == .selectOrg)
                    && env.session.invitationNotice != nil
            },
            set: { if !$0 { env.session.invitationNotice = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(env.session.invitationNotice ?? "")
        }
        #if DEBUG
        .modifier(DebugWindowFrame())
        #endif
        .task {
            if env.session.phase == .launching {
                await env.session.bootstrap()
            }
        }
    }

    /// Reloads the membership; a team change rebuilds a restricted member's shell after open edits, a full member's only if it changed.
    private func refreshAccess(teamChanged: Bool) async {
        let org = env.session.currentOrgID
        let identity = env.session.shellIdentity
        await env.session.refreshMembership()
        guard env.session.phase == .ready, env.session.currentOrgID == org, env.session.restricted else { return }
        if teamChanged, env.session.shellIdentity == identity {
            env.session.noteAccessMayHaveChanged(hold: !WorkspaceActivity.shared.idle)
        }
        if env.session.shellIdentity == identity {
            NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
        }
    }
}

/// Splash shown while the persisted session is validated: the breathing mark
/// on the theme's canvas, continuing the system launch color in either theme.
struct LaunchView: View {
    @Environment(\.colorScheme) private var scheme
    @State private var breathe = false

    var body: some View {
        ZStack {
            if scheme == .dark {
                SkyBackdrop()
            } else {
                Color("LaunchBackground").ignoresSafeArea()
            }
            WarmblyLogo()
                .fill(scheme == .dark ? Color.white : WTheme.ink)
                .frame(width: 56, height: 57)
                .shadow(
                    color: (scheme == .dark ? Color.white : WTheme.accent).opacity(breathe ? 0.4 : 0.08),
                    radius: breathe ? 28 : 10
                )
                .scaleEffect(breathe ? 1.06 : 0.96)
                .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: breathe)
                .onAppear { breathe = true }
        }
    }
}

/// The backend is down or unreachable but a session is stored: keep the
/// login, say so, and retry on a timer instead of dropping to sign-in.
struct UnreachableView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        ZStack {
            SkyBackdrop()
            VStack(spacing: 14) {
                WarmblyLogo()
                    .fill(WTheme.onSky)
                    .frame(width: 56, height: 57)
                Text("Can't reach Warmbly")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(WTheme.onSky)
                Text("You're still signed in. Retrying automatically.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.onSky.opacity(0.85))
                Button {
                    Task { await env.session.bootstrap() }
                } label: {
                    Text("Try again")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(WTheme.onSky)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .glassEffect(.regular.interactive(), in: Capsule())
                }
                .buttonStyle(TapScaleStyle())
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, env.session.phase == .unreachable else { break }
                await env.session.bootstrap()
            }
        }
    }
}

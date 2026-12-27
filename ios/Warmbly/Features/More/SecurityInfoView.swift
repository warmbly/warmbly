import SwiftUI

@MainActor
@Observable
final class MoreSecurityStore {
    var twoFA: TwoFactorStatus?
    var passkeys: [SecurityPasskey] = []
    var identities: [LinkedIdentity] = []
    var methods: ReauthOptions?
    var signIn: SessionStore.SignInOptions?
    var loadedOnce = false
    var isLoading = false
    var errorMessage: String?

    var twoFAEnabled: Bool? { twoFA?.enabled }

    func load(_ api: APIClient, session: SessionStore) async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            async let status: TwoFactorStatus = api.get("auth/2fa/status")
            // Bare array.
            async let keys: [SecurityPasskey] = api.get("auth/passkey/credentials")
            // Older servers have no identity list or methods; the rest of the page still works.
            async let linked: IdentityList? = try? api.get("auth/me/identities")
            async let ways: ReauthOptions? = try? api.get("auth/reauth/methods")
            async let options = session.fetchSignInOptions()
            twoFA = try await status
            passkeys = try await keys
            identities = await linked?.data ?? []
            methods = await ways
            signIn = await options
            loadedOnce = true
        } catch {
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }
}

/// `GET auth/me/identities`.
struct IdentityList: Decodable, Sendable {
    var data: [LinkedIdentity]
}

extension TwoFactorEnrollment: Identifiable {
    var id: String { otpauthURI }
}

/// Every sign-in method and protection: passkeys, authenticator and recovery codes, linked providers and password.
struct SecurityInfoView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var store = MoreSecurityStore()
    @State private var action = WorkspaceAction()
    @State private var ceremony = PasskeyCeremony()
    @State private var enrollment: TwoFactorEnrollment?
    @State private var codeSheet: TwoFactorCodeSheet.Purpose?
    @State private var renaming: SecurityPasskey?
    @State private var newName = ""
    @State private var deleting: SecurityPasskey?
    @State private var unlinking: LinkedIdentity?
    @State private var passwordLinkSent = false

    /// Signs in through the service that manages its workspace, which refuses new passwords, passkeys and second factors here.
    private var partnerAccount: Bool { env.session.user?.partnerAccount == true }

    private static let partnerManaged = "This account signs in through the service that manages your workspace"

    private var factors: Int {
        (store.twoFAEnabled == true ? 1 : 0) + (store.passkeys.isEmpty ? 0 : 1)
    }

    private var passkeysUsable: Bool { store.signIn?.passkeys == true && !partnerAccount }

    var body: some View {
        content
            .navigationTitle("Security")
            .surfaceTitleDisplayMode()
            .task { await reload() }
            .onChange(of: env.realtime.pulse(for: .me)) {
                Task { await reload() }
            }
            .workspaceAction(action)
            .sheet(item: $enrollment) { enrollment in
                TwoFactorEnrollSheet(enrollment: enrollment) { Task { await reload() } }
            }
            .sheet(item: Binding(
                get: { codeSheet.map(CodePurpose.init) },
                set: { codeSheet = $0?.purpose }
            )) { item in
                TwoFactorCodeSheet(purpose: item.purpose) { Task { await reload() } }
            }
            .alert("Rename passkey", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Save") { if let renaming { rename(renaming) } }
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
            } message: {
                Text("A name that says which device or password manager holds it.")
            }
            .confirmationDialog(
                "Delete \(deleting?.displayName ?? "this passkey")?",
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible,
                presenting: deleting
            ) { passkey in
                Button("Delete passkey", role: .destructive) { delete(passkey) }
            } message: { _ in
                Text("It stops working for signing in to Warmbly. The copy in your password manager can be removed there.")
            }
            .confirmationDialog(
                "Stop signing in with \(unlinking?.label ?? "this provider")?",
                isPresented: Binding(get: { unlinking != nil }, set: { if !$0 { unlinking = nil } }),
                titleVisibility: .visible,
                presenting: unlinking
            ) { identity in
                Button("Remove \(identity.label)", role: .destructive) { unlink(identity) }
            } message: { identity in
                Text("Other devices that signed in with \(identity.label) are signed out. Your workspaces and connected mailboxes are not affected.")
            }
    }

    private struct CodePurpose: Identifiable {
        var purpose: TwoFactorCodeSheet.Purpose
        var id: String { purpose == .disable ? "disable" : "regenerate" }
    }

    private func reload() async {
        // The account (and whether a partner manages it) is read again with the rest of the page.
        async let account: Void = env.session.refreshUser()
        await store.load(env.api, session: env.session)
        await account
    }

    @ViewBuilder
    private var content: some View {
        if !store.loadedOnce {
            if let message = store.errorMessage {
                ErrorStateView(title: "Couldn't load security settings", message: message) {
                    await reload()
                }
            } else {
                SkeletonRows(rows: 4)
            }
        } else {
            SettingsPage(title: "Security") {
                SettingsHero(
                    symbol: factors > 0 ? "checkmark.shield.fill" : "exclamationmark.shield.fill",
                    color: factors > 0 ? WTheme.positive : WTheme.warning,
                    title: factors > 0 ? "Your account is protected" : "Add a second step",
                    subtitle: factors > 0
                        ? "Signing in takes more than your password."
                        : "With only a password, anyone who learns it can sign in. A passkey or a code stops them."
                )
                passkeysSection
                twoFactorSection
                if !store.identities.isEmpty { identitiesSection }
                passwordSection
            }
            .refreshable { await reload() }
        }
    }

    // MARK: Passkeys

    private var passkeysSection: some View {
        SettingsSection(
            "Passkeys",
            footer: partnerAccount
                ? "\(Self.partnerManaged), so passkeys are added there."
                : passkeysUsable
                ? "Sign in with Face ID, Touch ID or a security key instead of a password. Adding or removing one asks you to confirm it's you."
                : "This server's passkeys can't be created in the app. Passkeys you already have are listed here, and you can still rename or remove them."
        ) {
            ForEach(store.passkeys) { passkey in
                passkeyRow(passkey)
            }
            if passkeysUsable {
                SettingsButtonRow(title: store.passkeys.isEmpty ? "Create a passkey" : "Add another passkey") {
                    addPasskey()
                }
            } else if store.passkeys.isEmpty {
                SettingsRow(icon: "person.badge.key.fill", color: SettingsPalette.templates, title: "No passkeys", accessory: .none)
            }
        }
    }

    private func passkeyRow(_ passkey: SecurityPasskey) -> some View {
        Menu {
            Button("Rename", systemImage: "pencil") {
                newName = passkey.name
                renaming = passkey
            }
            Button("Delete", systemImage: "trash", role: .destructive) { deleting = passkey }
        } label: {
            HStack(spacing: 12) {
                SettingsIcon(symbol: passkey.backupState ? "key.icloud.fill" : "key.fill", color: SettingsPalette.templates)
                VStack(alignment: .leading, spacing: 2) {
                    Text(passkey.displayName)
                        .font(.system(size: 16))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    Text(passkeyDetail(passkey))
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WTheme.inkTertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoreRowPressStyle())
        .accessibilityLabel("\(passkey.displayName), \(passkeyDetail(passkey))")
        .accessibilityHint("Shows rename and delete")
    }

    private func passkeyDetail(_ passkey: SecurityPasskey) -> String {
        var parts: [String] = []
        if let provider = passkey.provider, !provider.isEmpty, provider != passkey.name {
            parts.append(provider)
        } else if passkey.backupState {
            parts.append("Synced")
        }
        if let lastUsed = passkey.lastUsedAt {
            parts.append("Used \(WFormat.relative(lastUsed))")
        } else if let created = passkey.createdAt {
            parts.append("Added \(created.formatted(.dateTime.month(.abbreviated).day().year()))")
        } else {
            parts.append("Never used")
        }
        return parts.joined(separator: " · ")
    }

    private struct RegisterFinishBody: Encodable {
        var credential: PasskeyRegistrationJSON
    }

    private struct RenameBody: Encodable {
        var name: String
    }

    private func addPasskey() {
        action.run({ [ceremony, env] in
            let identity = await env.api.identity
            let options: PasskeyCreationEnvelope = try await env.api.post("auth/passkey/register/begin")
            try SessionStore.requireTrustedPasskeys(rpID: options.publicKey.rp.id)
            let credential: PasskeyRegistrationJSON
            do {
                credential = try await ceremony.register(options.publicKey)
            } catch PasskeyCeremony.Failure.cancelled {
                return
            }
            // The new passkey is registered only to the account and server that asked for it.
            guard identity == (await env.api.identity), await env.api.hasToken else { throw RequestScopeError.signedOut }
            let _: SecurityPasskey = try await env.api.post("auth/passkey/register/finish", body: RegisterFinishBody(credential: credential))
            await reload()
            action.notice = "Passkey added. You can sign in with it on any device it syncs to."
        }, announce: false)
    }

    private func rename(_ passkey: SecurityPasskey) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        renaming = nil
        // Optimistic: the row shows the new name at once and the reload settles it.
        if let index = store.passkeys.firstIndex(where: { $0.id == passkey.id }) { store.passkeys[index].name = name }
        action.run({ [env] in
            do {
                let _: SecurityPasskey = try await env.api.patch("auth/passkey/credentials/\(passkey.id)", body: RenameBody(name: name))
            } catch {
                await reload()
                throw error
            }
            await reload()
        }, announce: false)
    }

    private func delete(_ passkey: SecurityPasskey) {
        action.run({ [env] in
            let _: WorkspaceValue = try await env.api.delete("auth/passkey/credentials/\(passkey.id)")
            await reload()
        }, announce: false)
    }

    // MARK: Two-factor

    private var twoFactorSection: some View {
        let status = store.twoFA
        let on = status?.enabled == true
        let footer = on
            ? recoveryFooter(status)
            : partnerAccount
            ? "\(Self.partnerManaged), so a second step is set up there."
            : "A 6-digit code from an app like 1Password, asked for after your password."
        return SettingsSection("Authenticator app", footer: footer) {
            SettingsRow(
                icon: "lock.rotation", color: SettingsPalette.security, title: "Two-factor codes",
                subtitle: on ? status?.confirmedAt.map { "On since \($0.formatted(.dateTime.month(.abbreviated).day().year()))" } : nil,
                value: on ? "On" : "Off",
                valueColor: on ? WTheme.positive : WTheme.inkTertiary,
                dot: on ? WTheme.positive : nil,
                accessory: .none
            )
            if on {
                SettingsButtonRow(title: "Make new recovery codes") { codeSheet = .regenerate }
                SettingsButtonRow(title: "Turn off two-factor", role: .destructive) { codeSheet = .disable }
            } else if !partnerAccount {
                SettingsButtonRow(title: "Turn on two-factor") { startEnrollment() }
            }
        }
    }

    private func recoveryFooter(_ status: TwoFactorStatus?) -> String {
        guard let status, status.recoveryCodesTotal > 0 else { return "Recovery codes sign you in once each if you lose your authenticator." }
        let left = status.recoveryCodesRemaining
        if left == 0 { return "You have no recovery codes left. Make new ones so a lost phone can't lock you out." }
        return "\(left) of \(status.recoveryCodesTotal) recovery codes left." + (left <= 3 ? " Make new ones soon." : "")
    }

    private func startEnrollment() {
        action.run({ [env] in
            let started: TwoFactorEnrollment = try await env.api.post("auth/2fa/enroll/start")
            enrollment = started
        }, announce: false)
    }

    // MARK: Linked sign-ins

    private var identitiesSection: some View {
        SettingsSection("Sign-in methods", footer: "Removing one does not change your email address or touch mailboxes you send from.") {
            ForEach(store.identities) { identity in
                HStack(spacing: 12) {
                    SettingsIcon(symbol: identity.symbol, color: WTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(identity.label)
                            .font(.system(size: 16))
                            .foregroundStyle(WTheme.ink)
                        Text(identityDetail(identity))
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button("Remove", role: .destructive) { unlinking = identity }
                        .font(.system(size: 14.5, weight: .medium))
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(identity.label)")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
    }

    private func identityDetail(_ identity: LinkedIdentity) -> String {
        var parts: [String] = []
        if let email = identity.email, !email.isEmpty { parts.append(email) }
        if let created = identity.createdAt { parts.append("Linked \(created.formatted(.dateTime.month(.abbreviated).day().year()))") }
        if let used = identity.lastLoginAt { parts.append("Used \(WFormat.relative(used))") }
        return parts.joined(separator: " · ")
    }

    private func unlink(_ identity: LinkedIdentity) {
        action.run({ [env] in
            let path = "auth/me/identities/" + (identity.provider.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? identity.provider)
            let _: WorkspaceValue = try await env.api.delete(path)
            await reload()
        }, announce: false)
    }

    // MARK: Password

    @ViewBuilder
    private var passwordSection: some View {
        // Only an account with no password is offered one; changing an existing password lives in Profile.
        if store.methods?.password == false, store.signIn?.passwordLogin != false, !partnerAccount {
            SettingsSection(
                "Password",
                footer: passwordLinkSent
                    ? "Open the link we sent to \(env.session.user?.email ?? "your email") within an hour. Setting the password signs out every device."
                    : "You sign in through a provider. We email \(env.session.user?.email ?? "you") a link so you can also sign in with your email and a password."
            ) {
                SettingsRow(icon: "key.horizontal.fill", color: SettingsPalette.security, title: "Password", value: "Not set", accessory: .none)
                SettingsButtonRow(title: passwordLinkSent ? "Send the link again" : "Email me a link", done: passwordLinkSent) {
                    action.run({ [env] in
                        let _: WorkspaceValue = try await env.api.post("auth/me/password/link")
                        passwordLinkSent = true
                    }, announce: false)
                }
            }
        }
    }
}

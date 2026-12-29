import PhotosUI
import SwiftUI

@MainActor
@Observable
final class MoreProfileStore {
    var sessions: [UserSession] = []
    var loadedOnce = false
    var isLoading = false
    var errorMessage: String?
    /// Whether the account signs in with a password; nil until the server says.
    var hasPassword: Bool?
    /// False when this server turned password sign-in off, so a password cannot be set; nil until it says.
    var passwordLogin: Bool?
    /// The account the loaded sessions belong to; a list for another one is never shown.
    private var owner: String?

    func load(_ api: APIClient, userID: String?) async {
        guard !isLoading, let userID else { return }
        if owner != userID {
            sessions = []
            loadedOnce = false
            hasPassword = nil
            passwordLogin = nil
            owner = userID
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let identity = await api.identity
        async let methods: ReauthMethods? = try? api.get("auth/reauth/methods")
        async let config: PasswordLoginConfig? = try? api.get("auth/config", authorized: false)
        do {
            // Bare array; current session floated first by the backend.
            let loaded: [UserSession] = try await api.get("auth/sessions")
            guard identity == (await api.identity), owner == userID else { return }
            sessions = loaded
            loadedOnce = true
        } catch {
            guard identity == (await api.identity), owner == userID else { return }
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
        let ways = await methods
        guard identity == (await api.identity), owner == userID else { return }
        if let ways { hasPassword = ways.password }
        let policy = await config
        guard identity == (await api.identity), owner == userID else { return }
        if let policy { passwordLogin = policy.passwordLogin ?? true }
    }

    /// The one `auth/config` field this screen reads: a server with password sign-in off refuses a set-password link.
    private struct PasswordLoginConfig: Decodable {
        var passwordLogin: Bool?
        enum CodingKeys: String, CodingKey { case passwordLogin = "password_login" }
    }

    func revokeSession(_ api: APIClient, id: String) async throws {
        let _: EmptyBody = try await api.delete("auth/sessions/\(id)")
        sessions.removeAll { $0.id == id }
    }

    func revokeOthers(_ api: APIClient) async throws {
        let _: EmptyBody = try await api.delete("auth/sessions")
        sessions = sessions.filter { $0.current == true }
    }
}

/// Who you are, how you sign in and where you're signed in: an identity
/// header, the name card that saves in place, a password section that opens
/// when asked, and every device with a session.
struct ProfileSettingsView: View {
    @Environment(AppEnvironment.self) private var env
    /// Signs in through the service that manages its workspace, which owns its password and sign-ins.
    private var partnerAccount: Bool { env.session.user?.partnerAccount == true }
    @State private var store = MoreProfileStore()

    @State private var firstName = ""
    @State private var lastName = ""
    @State private var seeded = false
    @State private var savingProfile = false
    @State private var profileSaved = false

    @State private var editingPassword = false
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var changingPassword = false
    @State private var passwordChanged = false
    /// Off by default and cleared after every attempt, so it is never sent true by accident.
    @State private var revokeAPICredentials = false
    @State private var confirmPasswordChange = false
    @State private var passwordNotice: String?
    /// A call the server refused until the member signs in again; it runs once they do.
    @State private var reauthRetry: (@MainActor () -> Void)?

    @State private var confirmRevokeOthers = false
    @State private var actionError: String?

    @State private var photoItem: PhotosPickerItem?
    @State private var pickingPhoto = false
    @State private var avatarBusy = false
    @State private var confirmRemoveAvatar = false

    @State private var confirmPasswordLink = false
    @State private var sendingLink = false
    @State private var linkSentTo: String?

    @State private var undoSeconds: Int?
    @State private var savingUndo = false
    @FocusState private var focus: Field?

    private enum Field { case first, last, current, new, confirm }

    var body: some View {
        SettingsPage(title: "Profile") {
            identityHeader
            nameSection
            passwordSection
            preferencesSection
            timeZonesSection
            sessionsSection
            DeleteAccountSection()
        }
        .photosPicker(isPresented: $pickingPhoto, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            uploadAvatar(item)
        }
        .confirmationDialog("Remove your photo?", isPresented: $confirmRemoveAvatar, titleVisibility: .visible) {
            Button("Remove photo", role: .destructive) { removeAvatar() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Teammates see your initials instead.")
        }
        .confirmationDialog("Email a link to set a password?", isPresented: $confirmPasswordLink, titleVisibility: .visible) {
            Button("Send link") { sendPasswordLink() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Setting the password signs out every device. You then sign in with your email and the new password.")
        }
        .task {
            seedIfNeeded()
            await store.load(env.api, userID: env.session.user?.id)
        }
        .onChange(of: env.realtime.pulse(for: .me)) {
            Task { await store.load(env.api, userID: env.session.user?.id) }
        }
        .refreshable {
            await env.session.refreshUser()
            await store.load(env.api, userID: env.session.user?.id)
        }
        .confirmationDialog(
            "Sign out every other device?",
            isPresented: $confirmRevokeOthers,
            titleVisibility: .visible
        ) {
            Button("Sign out other devices", role: .destructive) {
                Task { await revokeOthers() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This device stays signed in.")
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
        .confirmationDialog(
            revokeAPICredentials ? "Change password and sign out apps and API keys?" : "Change your password?",
            isPresented: $confirmPasswordChange,
            titleVisibility: .visible
        ) {
            Button(revokeAPICredentials ? "Change and sign out everything" : "Change password",
                   role: revokeAPICredentials ? .destructive : nil) { changePassword() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(revokeAPICredentials
                ? "Every other device is signed out. Apps you've authorized and the API keys you created stop working too, which can break integrations until they're set up again."
                : "Every other device is signed out. This one stays signed in.")
        }
        .alert("Password changed", isPresented: Binding(
            get: { passwordNotice != nil },
            set: { if !$0 { passwordNotice = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(passwordNotice ?? "")
        }
        .sheet(isPresented: Binding(
            get: { reauthRetry != nil },
            set: { if !$0 { reauthRetry = nil } }
        )) {
            ReauthSheet(reason: "This change needs a recent sign-in.", actionTitle: "Confirm and continue") {
                let retry = reauthRetry
                reauthRetry = nil
                retry?()
            }
        }
        .onChange(of: env.session.user?.id) {
            // Nothing typed for one account is sent for another.
            resetPassword()
            reauthRetry = nil
        }
    }

    /// Shows a refusal, or asks for a fresh sign-in and runs `retry` once it is given.
    private func handle(_ error: Error, retry: @escaping @MainActor () -> Void) {
        if let failure = error as? APIError, failure.code == "reauth_required" {
            reauthRetry = retry
            return
        }
        if error is CancellationError || (error as? RequestScopeError) == .signedOut { return }
        actionError = (error as? APIError)?.errorDescription ?? error.localizedDescription
    }

    private func seedIfNeeded() {
        guard !seeded, let user = env.session.user else { return }
        firstName = user.firstName ?? ""
        lastName = user.lastName ?? ""
        seeded = true
    }

    // MARK: Identity

    @ViewBuilder
    private var identityHeader: some View {
        if let user = env.session.user {
            VStack(spacing: 10) {
                Menu {
                    Button {
                        pickingPhoto = true
                    } label: {
                        Label(user.avatarURL?.isEmpty == false ? "Choose a new photo" : "Add a photo", systemImage: "photo.on.rectangle")
                    }
                    if user.avatarURL?.isEmpty == false {
                        Button(role: .destructive) {
                            confirmRemoveAvatar = true
                        } label: {
                            Label("Remove photo", systemImage: "trash")
                        }
                    }
                } label: {
                    WAvatar(name: user.displayName, imageURL: user.avatarURL, seed: user.id, size: 92)
                        .overlay(Circle().strokeBorder(GroupedSurface.card, lineWidth: 4))
                        .overlay {
                            if avatarBusy {
                                Circle().fill(.black.opacity(0.35))
                                ProgressView().tint(.white)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(WTheme.ink)
                                .frame(width: 30, height: 30)
                                .background(GroupedSurface.card, in: Circle())
                                .overlay(Circle().strokeBorder(WTheme.hairline, lineWidth: 1))
                                .offset(x: 2, y: 2)
                        }
                        .shadow(color: .black.opacity(0.08), radius: 14, y: 6)
                }
                .buttonStyle(.plain)
                .disabled(avatarBusy)
                .accessibilityLabel("Profile photo")
                .accessibilityHint("Change or remove your photo")
                Text(user.displayName)
                    .displayFont(26, weight: .semibold)
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .padding(.top, 4)
                Text(user.email)
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if env.session.memberships.count > 1 {
                    Text("Member of \(env.session.memberships.count) workspaces")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(WTheme.inkSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(WTheme.fill, in: Capsule())
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 8)
            .animation(.snappy, value: user.displayName)
        }
    }

    // MARK: Name

    private var profileDirty: Bool {
        firstName.trimmingCharacters(in: .whitespaces) != (env.session.user?.firstName ?? "")
            || lastName.trimmingCharacters(in: .whitespaces) != (env.session.user?.lastName ?? "")
    }

    private var profileValid: Bool {
        let f = firstName.trimmingCharacters(in: .whitespaces)
        let l = lastName.trimmingCharacters(in: .whitespaces)
        return !f.isEmpty && !l.isEmpty && f.count <= 50 && l.count <= 50
    }

    private var nameSection: some View {
        SettingsSection("Name", footer: "Teammates see this name on everything you touch.", dividerLeading: 16) {
            SettingsFieldRow(label: "First name") {
                TextField("First name", text: $firstName)
                    .textContentType(.givenName)
                    .submitLabel(.next)
                    .focused($focus, equals: .first)
                    .onSubmit { focus = .last }
            }
            SettingsFieldRow(label: "Last name") {
                TextField("Last name", text: $lastName)
                    .textContentType(.familyName)
                    .submitLabel(.done)
                    .focused($focus, equals: .last)
                    .onSubmit { if profileDirty, profileValid { saveProfile() } }
            }
            if profileDirty || savingProfile || profileSaved {
                SettingsButtonRow(
                    title: profileSaved && !profileDirty ? "Saved" : "Save changes",
                    busy: savingProfile,
                    done: profileSaved && !profileDirty,
                    disabled: !profileDirty || !profileValid
                ) {
                    saveProfile()
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.snappy, value: profileDirty)
        .animation(.snappy, value: profileSaved)
    }

    private func saveProfile() {
        guard !savingProfile else { return }
        focus = nil
        savingProfile = true
        profileSaved = false
        Task {
            do {
                // 204; refetch /auth/me for the updated profile.
                let _: EmptyBody = try await env.api.patch(
                    "auth/me",
                    body: MoreProfileBody(
                        firstName: firstName.trimmingCharacters(in: .whitespaces),
                        lastName: lastName.trimmingCharacters(in: .whitespaces)
                    )
                )
                await env.session.refreshUser()
                profileSaved = true
                try? await Task.sleep(for: .seconds(2))
                profileSaved = false
            } catch {
                actionError = error.localizedDescription
            }
            savingProfile = false
        }
    }

    // MARK: Password

    private var passwordValid: Bool {
        !currentPassword.isEmpty && newPassword.count >= 8 && confirmPassword == newPassword
    }

    /// 0 to 4: length and the mix of character kinds. The server has the final say.
    private var strength: Int {
        guard !newPassword.isEmpty else { return 0 }
        var score = newPassword.count >= 8 ? 1 : 0
        if newPassword.count >= 12 { score += 1 }
        let kinds = [
            newPassword.contains(where: \.isLowercase),
            newPassword.contains(where: \.isUppercase),
            newPassword.contains(where: \.isNumber),
            newPassword.contains(where: { !$0.isLetter && !$0.isNumber }),
        ].filter { $0 }.count
        if kinds >= 3 { score += 1 }
        if kinds == 4, newPassword.count >= 14 { score += 1 }
        return max(1, score)
    }

    private var strengthLabel: (String, Color) {
        switch strength {
        case 0, 1: (newPassword.count < 8 ? "Too short" : "Weak", WTheme.negative)
        case 2: ("Fair", WTheme.warning)
        case 3: ("Good", WTheme.positive)
        default: ("Strong", WTheme.positive)
        }
    }

    private var passwordFooter: String? {
        if partnerAccount {
            return "This account signs in through the service that manages your workspace, so its password is changed there."
        }
        if store.hasPassword == false, store.passwordLogin == false {
            return "This server signs everyone in without a password, so none can be set. Keep using the sign-in methods you have."
        }
        if store.hasPassword == false {
            return linkSentTo == nil
                ? "We email a link so you can also sign in with your email and a password. Your account and workspaces stay the same."
                : "Open the link within an hour. Setting the password signs out every device."
        }
        return editingPassword ? "At least 8 characters, and not one that has shown up in a known breach. Changing it signs out every other device; this one stays signed in." : nil
    }

    private var passwordSection: some View {
        SettingsSection(
            "Password",
            footer: passwordFooter,
            dividerLeading: editingPassword ? 16 : 58
        ) {
            if partnerAccount {
                SettingsRow(
                    icon: "key.fill", color: SettingsPalette.security, title: "Password",
                    subtitle: "Managed by your workspace's provider", accessory: .none
                )
            } else if store.hasPassword == false, store.passwordLogin == false {
                SettingsRow(
                    icon: "key.fill", color: SettingsPalette.security, title: "Password",
                    subtitle: "Password sign-in is off on this server", accessory: .none
                )
            } else if store.hasPassword == false {
                Button {
                    confirmPasswordLink = true
                } label: {
                    SettingsRow(
                        icon: "key.fill", color: SettingsPalette.security, title: "Set a password",
                        subtitle: linkSentTo == nil ? "You sign in through a provider" : "Link sent to \(linkSentTo ?? "")",
                        value: sendingLink ? nil : (linkSentTo == nil ? "Not set" : "Send again"),
                        accessory: .none
                    )
                    .overlay(alignment: .trailing) {
                        if sendingLink { ProgressView().controlSize(.small).padding(.trailing, 16) }
                    }
                }
                .buttonStyle(MoreRowPressStyle())
                .disabled(sendingLink)
            } else if !editingPassword {
                Button {
                    withAnimation(.snappy) { editingPassword = true }
                    focus = .current
                } label: {
                    SettingsRow(
                        icon: "key.fill", color: SettingsPalette.security, title: "Change password",
                        value: passwordChanged ? "Updated" : nil, valueColor: WTheme.positive,
                        dot: passwordChanged ? WTheme.positive : nil
                    )
                }
                .buttonStyle(MoreRowPressStyle())
            } else {
                SettingsFieldRow(label: "Current password") {
                    SecureField("Required", text: $currentPassword)
                        .textContentType(.password)
                        .focused($focus, equals: .current)
                        .submitLabel(.next)
                        .onSubmit { focus = .new }
                }
                SettingsFieldRow(label: "New password") {
                    VStack(alignment: .leading, spacing: 8) {
                        SecureField("At least 8 characters", text: $newPassword)
                            .textContentType(.newPassword)
                            .focused($focus, equals: .new)
                            .submitLabel(.next)
                            .onSubmit { focus = .confirm }
                        if !newPassword.isEmpty {
                            strengthMeter
                                .transition(.opacity)
                        }
                    }
                }
                SettingsFieldRow(label: "Confirm new password") {
                    HStack {
                        SecureField("Repeat it", text: $confirmPassword)
                            .textContentType(.newPassword)
                            .focused($focus, equals: .confirm)
                            .submitLabel(.done)
                            .onSubmit { if passwordValid { confirmPasswordChange = true } }
                        if !confirmPassword.isEmpty {
                            Image(systemName: confirmPassword == newPassword ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(confirmPassword == newPassword ? WTheme.positive : WTheme.negative)
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                }
                SettingsToggleRow(
                    icon: "key.horizontal.fill", color: WTheme.negative,
                    title: "Also sign out apps and API keys",
                    subtitle: "Ends the apps you've authorized and the API keys you created. Integrations using them stop until they're set up again.",
                    isOn: $revokeAPICredentials, disabled: changingPassword
                )
                HStack(spacing: 0) {
                    SettingsButtonRow(title: "Cancel", disabled: changingPassword) {
                        withAnimation(.snappy) { resetPassword() }
                    }
                    Rectangle().fill(WTheme.hairline).frame(width: 1, height: 28)
                    SettingsButtonRow(title: "Update password", busy: changingPassword, disabled: !passwordValid) {
                        confirmPasswordChange = true
                    }
                }
            }
        }
        .animation(.snappy, value: newPassword.isEmpty)
    }

    private var strengthMeter: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(0 ..< 4, id: \.self) { index in
                    Capsule()
                        .fill(index < strength ? strengthLabel.1 : WTheme.fill)
                        .frame(height: 4)
                }
            }
            Text(strengthLabel.0)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(strengthLabel.1)
                .frame(width: 66, alignment: .trailing)
        }
        .animation(.snappy, value: strength)
    }

    private func resetPassword() {
        editingPassword = false
        revokeAPICredentials = false
        currentPassword = ""
        newPassword = ""
        confirmPassword = ""
        focus = nil
    }

    private func changePassword() {
        guard !changingPassword, passwordValid, !partnerAccount, let userID = env.session.user?.id else { return }
        let current = currentPassword
        let next = newPassword
        let revoke = revokeAPICredentials
        changingPassword = true
        passwordChanged = false
        Task {
            defer { changingPassword = false }
            do {
                // The session store swaps in this device's new session before anything else asks the API.
                try await env.session.changePassword(current: current, new: next, revokeAPICredentials: revoke)
                guard env.session.user?.id == userID else { return }
                withAnimation(.snappy) { resetPassword() }
                passwordChanged = true
                passwordNotice = revoke
                    ? "Every other device, the apps you authorized and the API keys you created were signed out."
                    : "Every other device was signed out."
                await store.load(env.api, userID: userID)
            } catch {
                // Only the option can be refused alone, so it is cleared for the retry.
                if (error as? APIError)?.code == "api_credentials_revoke_unsupported" { revokeAPICredentials = false }
                handle(error) { changePassword() }
            }
        }
    }

    // MARK: Preferences

    private static let undoChoices = [5, 10, 15, 20, 30, 45, 60, 90, 120]

    private var undoBinding: Binding<Int> {
        Binding(
            get: { undoSeconds ?? env.session.user?.undoSendSeconds ?? 30 },
            set: { saveUndo($0) }
        )
    }

    private var preferencesSection: some View {
        SettingsSection(
            "Sending",
            footer: "How long a sent reply waits before it leaves, so you can take it back. It follows your account to every workspace and device."
        ) {
            HStack(spacing: 12) {
                SettingsIcon(symbol: "arrow.uturn.backward.circle.fill", color: SettingsPalette.templates)
                Text("Undo send")
                    .font(.system(size: 16))
                    .foregroundStyle(WTheme.ink)
                Spacer(minLength: 8)
                if savingUndo { ProgressView().controlSize(.small) }
                Picker("Undo send", selection: undoBinding) {
                    ForEach(Self.undoChoices, id: \.self) { seconds in
                        Text(Self.undoLabel(seconds)).tag(seconds)
                    }
                    let current = undoBinding.wrappedValue
                    if !Self.undoChoices.contains(current) {
                        Text(Self.undoLabel(current)).tag(current)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(WTheme.inkSecondary)
                .disabled(savingUndo)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 52)
        }
    }

    private static func undoLabel(_ seconds: Int) -> String {
        seconds < 60 ? "\(seconds) seconds" : seconds == 60 ? "1 minute" : seconds % 60 == 0 ? "\(seconds / 60) minutes" : "\(seconds) seconds"
    }

    private struct UndoSendBody: Encodable {
        var undoSendSeconds: Int
        enum CodingKeys: String, CodingKey { case undoSendSeconds = "undo_send_seconds" }
    }

    /// Shows the choice at once and puts it back when the server refuses it.
    private func saveUndo(_ seconds: Int) {
        let previous = undoBinding.wrappedValue
        guard seconds != previous, !savingUndo else { return }
        undoSeconds = seconds
        savingUndo = true
        Task {
            defer { savingUndo = false }
            do {
                let _: WorkspaceValue = try await env.api.put("auth/me/send-preferences", body: UndoSendBody(undoSendSeconds: min(max(seconds, 5), 120)))
                await env.session.refreshUser()
            } catch {
                undoSeconds = previous
                actionError = (error as? APIError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    // MARK: Time zones

    private var timeZonesSection: some View {
        SettingsSection("Time", footer: "Where this device, the workspace, campaigns and mailboxes keep their clocks.") {
            NavigationLink { ProfileTimeZonesView() } label: {
                SettingsRow(icon: "clock.fill", color: SettingsPalette.organization, title: "Time zones", value: TimeZone.current.identifier)
            }
            .buttonStyle(MoreRowPressStyle())
        }
    }

    // MARK: Photo and password link

    private func uploadAvatar(_ item: PhotosPickerItem) {
        guard !avatarBusy else { return }
        avatarBusy = true
        Task {
            defer { avatarBusy = false }
            do {
                // The server takes up to 2 MB; a 512 px JPEG stays well under it.
                guard let raw = try await item.loadTransferable(type: Data.self),
                      let data = AdminImage.encode(raw, png: false, side: 512)
                else { throw WorkspaceIssue("That image couldn't be read. Try another one.") }
                let _: WorkspaceValue = try await env.api.postMultipart(
                    "auth/me/avatar", fields: [:],
                    file: .init(field: "file", filename: "avatar.jpg", mimeType: "image/jpeg", data: data)
                )
                await env.session.refreshUser()
            } catch {
                actionError = (error as? APIError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func removeAvatar() {
        guard !avatarBusy else { return }
        avatarBusy = true
        Task {
            defer { avatarBusy = false }
            do {
                _ = try await env.api.change(.delete, "auth/me/avatar")
                await env.session.refreshUser()
            } catch {
                actionError = (error as? APIError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func sendPasswordLink() {
        guard !sendingLink, store.passwordLogin != false else { return }
        sendingLink = true
        Task {
            defer { sendingLink = false }
            do {
                _ = try await env.api.change(.post, "auth/me/password/link")
                withAnimation(.snappy) { linkSentTo = env.session.user?.email }
            } catch let error as APIError where error.code == "password_login_disabled" {
                // The server turned password sign-in off since this screen loaded.
                withAnimation(.snappy) { store.passwordLogin = false }
            } catch {
                actionError = (error as? APIError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    // MARK: Devices

    private var otherSessions: Int { store.sessions.filter { $0.current != true }.count }

    @ViewBuilder
    private var sessionsSection: some View {
        SettingsSection(
            "Signed-in devices",
            footer: store.loadedOnce && otherSessions > 0 ? "Tap a device to sign it out. Signing out ends its session right away." : nil
        ) {
            if !store.loadedOnce {
                if let message = store.errorMessage {
                    HStack {
                        Text(message)
                            .font(.system(size: 14))
                            .foregroundStyle(WTheme.inkSecondary)
                        Spacer()
                        Button("Retry") {
                            Task { await store.load(env.api, userID: env.session.user?.id) }
                        }
                        .font(.system(size: 15, weight: .medium))
                    }
                    .padding(16)
                } else {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Loading devices")
                            .font(.system(size: 15))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                    .padding(16)
                }
            } else {
                ForEach(store.sessions) { session in
                    if session.current == true {
                        sessionRow(session)
                    } else {
                        Menu {
                            Button(role: .destructive) {
                                Task { await revoke(session) }
                            } label: {
                                Label("Sign out this device", systemImage: "rectangle.portrait.and.arrow.right")
                            }
                        } label: {
                            sessionRow(session)
                        }
                        .buttonStyle(MoreRowPressStyle())
                    }
                }
                if otherSessions > 0 {
                    SettingsButtonRow(title: otherSessions == 1 ? "Sign out the other device" : "Sign out \(otherSessions) other devices", role: .destructive) {
                        confirmRevokeOthers = true
                    }
                }
            }
        }
        .animation(.snappy, value: store.sessions.count)
    }

    private func sessionRow(_ session: UserSession) -> some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: deviceIcon(session), color: session.current == true ? WTheme.positive : SettingsPalette.profile, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(deviceTitle(session))
                    .font(.system(size: 16))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                Text(sessionDetail(session))
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if session.current == true {
                StatusPill(text: "This device", tone: .emerald)
            } else if let active = session.lastActiveAt {
                Text(WFormat.relative(active))
                    .font(.system(size: 13.5))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkTertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }

    private func deviceIcon(_ session: UserSession) -> String {
        let os = (session.os ?? "").lowercased()
        let browser = (session.browser ?? "").lowercased()
        if os.contains("ios") || os.contains("iphone") || os.contains("android") { return "iphone" }
        if os.contains("ipad") { return "ipad" }
        if browser.contains("curl") || browser.contains("api") { return "terminal.fill" }
        return "laptopcomputer"
    }

    private func deviceTitle(_ session: UserSession) -> String {
        let parts = [session.browser, session.os].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? "Unknown device" : parts.joined(separator: " on ")
    }

    private func sessionDetail(_ session: UserSession) -> String {
        var parts: [String] = []
        let location = [session.locationCity, session.locationCountry]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        if !location.isEmpty { parts.append(location) }
        if let provider = session.authProvider, !provider.isEmpty {
            parts.append("via \(provider.capitalized)")
        }
        return parts.isEmpty ? "Location unknown" : parts.joined(separator: " · ")
    }

    private func revoke(_ session: UserSession) async {
        do {
            try await store.revokeSession(env.api, id: session.id)
        } catch {
            handle(error) { Task { await revoke(session) } }
        }
    }

    private func revokeOthers() async {
        let owner = await env.session.rememberedDeviceOwner()
        do {
            try await store.revokeOthers(env.api)
            // The server stopped trusting every remembered browser, this one included; forgotten here only for the same account.
            if let owner { await env.session.forgetRememberedDevice(for: owner) }
        } catch {
            handle(error) { Task { await revokeOthers() } }
        }
    }
}

import Combine
import SwiftUI

/// The signed-out experience, laid out like the web's: one short list of ways
/// in beside the picture (above it on a phone). Apple, Google, single sign-on, a
/// passkey, or an address that gets an emailed 6-digit code (or takes a
/// password), then an optional TOTP.
struct AuthFlowView: View {
    private enum Step: Equatable {
        /// The ways in, or the address form itself when email is the only one.
        case email
        case address
        case password
        case verify(session: String)
        case twoFA(pendingToken: String)
        /// The password was an issued initial one; the holder chooses their own.
        case newPassword(pendingToken: String)
        /// Apple or Google signed in to an address that already has a password.
        case link(SSOLinkChallenge)
        /// A proven address nobody has signed up with.
        case noAccount(ProvenAddress)
        case resetSent
    }

    /// The emailed code stays good after `no_account`, so the same one creates the account.
    private struct ProvenAddress: Equatable {
        var session: String
        var code: String
        var block: SignUpBlock?
    }

    /// Why an account can't be created for a proven address.
    private enum SignUpBlock: String {
        case inviteOnly = "registration_invite_only"
        case closed = "registration_closed"
        case invitationInvalid = "invitation_invalid"
        case portal = "portal_registration_closed"

        var message: String {
            switch self {
            case .inviteOnly: "This server creates accounts only from an invitation. Ask an administrator to invite you."
            case .closed: "This server doesn't take new sign-ups."
            case .invitationInvalid: "The invitation is invalid, expired or for a different address. Ask whoever invited you for a new one."
            case .portal: "Accounts here are created from an invitation. Open the link in the one you received."
            }
        }
    }

    /// What the code on screen completes.
    private enum CodeKind {
        case login, register, email
    }

    private enum Mode {
        case signIn, signUp
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router

    @State private var step = Step.email
    @State private var direction = 1.0
    @State private var mode = Mode.signIn
    @State private var email = ""
    @State private var password = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var code = ""
    @State private var recoveryCode = ""
    @State private var useRecovery = false
    @State private var codeKind = CodeKind.login
    /// "Remember this device for 30 days" on a password sign-in's emailed code; off until chosen.
    @State private var rememberDevice = false
    /// The last code submission failed for a reason a retry can fix (offline, throttled, server error), so the code is kept.
    @State private var codeRetryable = false
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var errorPulse = 0
    @State private var infoMessage: String?
    @State private var resendRemaining = 0
    @State private var providers: AuthProvidersInfo?
    @State private var showServerConfig = false
    /// The server a sign-in in progress is talking to, read when the settings sheet opens.
    @State private var originBeforeSettings = AppConfig.serverOrigin
    /// A chosen password whose save went unanswered, so it may be the account's password now.
    @State private var unconfirmedPassword: String?
    @State private var providersGeneration = 0
    @State private var modeSwitchEdge = Edge.trailing
    @State private var signInOptions: SessionStore.SignInOptions?
    @State private var passkeyCeremony = PasskeyCeremony()
    @State private var showInvitation = false
    @State private var showResetLink = false
    /// The invitation whose address and mode were last put on screen, so a repeat render never overwrites later edits.
    @State private var appliedInvitation: SessionStore.PendingInvitation?
    /// An invitation put on screen before the server's registration policy was known; settled once it loads.
    @State private var invitationAwaitsOptions = false
    /// The sheet content's own height; the sheet is that tall when it fits and scrolls when it doesn't.
    @State private var sheetContentHeight: CGFloat?

    @FocusState private var focusedField: Field?

    private enum Field { case email, password, newPassword, confirmPassword, recovery }

    var body: some View {
        stepScreen
        .sensoryFeedback(.impact(weight: .light), trigger: step)
        .sensoryFeedback(.error, trigger: errorPulse)
        // The sheet can change the server, so the sign-in options are read again when it closes.
        .sheet(isPresented: $showServerConfig, onDismiss: settingsClosed) { ServerConfigSheet() }
        .sheet(isPresented: $showInvitation) {
            InvitationLinkSheet { invitation, _ in acceptInvitationLink(invitation) }
        }
        .sheet(isPresented: $showResetLink) {
            PasswordResetLinkSheet(email: email) { passwordWasReset() }
        }
        .task(id: providersGeneration) {
            providers = nil
            signInOptions = nil
            async let options = env.session.fetchSignInOptions()
            let loaded = await env.session.fetchSignInProviders()
            let extra = await options
            if !Task.isCancelled {
                providers = loaded
                signInOptions = extra
                settleInvitationMode()
            }
        }
        // An invitation opened from a link while signed out is put on screen like one pasted here, once.
        .onChange(of: env.session.pendingInvitation, initial: true) { _, _ in syncPendingInvitation() }
        .onChange(of: busy) { _, _ in syncPendingInvitation() }
        .onChange(of: mode) { _, _ in invitationAwaitsOptions = false }
        #if DEBUG
        // Scripted runs can open a later step (WARMBLY_DEBUG_AUTH) to see it.
        .onAppear {
            guard let target = ProcessInfo.processInfo.environment["WARMBLY_DEBUG_AUTH"] else { return }
            email = "dev@warmbly.com"
            switch target {
            case "signup": mode = .signUp
            case "address": step = .address
            case "password": step = .password
            case "verify": step = .verify(session: "debug")
            case "emailcode":
                codeKind = .email
                resendRemaining = Self.emailCodeWait
                step = .verify(session: "debug")
            case "noaccount": step = .noAccount(ProvenAddress(session: "debug", code: "000000"))
            case "twofa": step = .twoFA(pendingToken: "debug")
            case "newpassword": step = .newPassword(pendingToken: "debug")
            case "link": step = .link(SSOLinkChallenge(pendingToken: "debug", email: email, provider: "google"))
            case "reset": step = .resetSent
            case "server": openSettings()
            default: break
            }
        }
        #endif
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            if resendRemaining > 0 {
                withAnimation(.easeOut(duration: 0.3)) { resendRemaining -= 1 }
            }
        }
    }

    private var stepTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: direction > 0 ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: direction > 0 ? .leading : .trailing).combined(with: .opacity)
        )
    }

    private func go(to next: Step, direction dir: Double = 1) {
        errorMessage = nil
        direction = dir
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
            step = next
        }
    }

    // MARK: - Screen

    private var stepScreen: some View {
        FlowScreen(picture: step == .email && focusedField == nil ? .opening : .beside) {
            FlowTopBar(
                showsLogo: step == .email && focusedField != nil,
                onBack: step == .email ? nil : { goBackOneStep() }
            ) {
                FlowBarButton(symbol: "gearshape", label: "Settings") { openSettings() }
            }
        } form: {
            formArea
        }
    }

    /// The form. Content resizes with a spring as steps swap. It is as tall as
    /// its content wherever that fits, and scrolls on a short screen, in
    /// landscape or at large text sizes, so every control stays reachable above the keyboard.
    private var formArea: some View {
        ScrollView {
            sheetContent
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) { sheetContentHeight = height }
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .frame(maxHeight: sheetContentHeight ?? .infinity)
    }

    private var sheetContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                switch step {
                case .email:
                    emailStep
                case .address:
                    addressStep
                case .password:
                    passwordStep
                case .verify:
                    verifyStep
                case .twoFA:
                    twoFAStep
                case .newPassword:
                    newPasswordStep
                case let .link(challenge):
                    linkStep(challenge)
                case let .noAccount(proven):
                    noAccountStep(proven)
                case .resetSent:
                    resetSentStep
                }
            }
            .transition(stepTransition)

            if infoMessage != nil || errorMessage != nil {
                Group {
                    if let infoMessage {
                        Text(infoMessage)
                            .foregroundStyle(WTheme.positive)
                    }
                    if let errorMessage {
                        Text(errorMessage)
                            .foregroundStyle(WTheme.negative)
                    }
                }
                .font(.system(size: 14))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 14)
                .transition(.opacity)
            }
        }
        .modifier(FlowFormPadding())
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { focusedField = nil }
    }

    private func goBackOneStep() {
        switch step {
        case .address:
            infoMessage = nil
            go(to: .email, direction: -1)
        case .password, .resetSent:
            go(to: formStep, direction: -1)
        case .noAccount:
            guard !busy else { return }
            useAnotherAddress()
        case .verify:
            code = ""
            infoMessage = nil
            go(to: codeKind == .email ? formStep : .password, direction: -1)
        case .newPassword:
            // A save in flight finishes the sign-in it started.
            guard !busy else { return }
            // The issued password opens a fresh challenge when entered again.
            password = ""
            newPassword = ""
            confirmPassword = ""
            go(to: .password, direction: -1)
        case .twoFA, .link:
            restart()
        default:
            break
        }
    }

    // MARK: - Shared sheet pieces

    private func sheetTitle(_ title: String, _ subtitle: String) -> some View { FlowTitle(title, subtitle) }

    private func primaryButton(_ title: String, disabled: Bool, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            FlowPrimaryLabel(title: title, busy: busy, enabled: !disabled)
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(busy || disabled)
    }

    /// A second choice under a form.
    private func quietButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.system(size: 15))
            .foregroundStyle(WTheme.inkSecondary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .disabled(busy)
    }

    private func authField(_ content: some View, focused: Bool) -> some View {
        content.flowField(focused: focused)
    }

    /// The address entered earlier, as a tappable chip that goes back a step.
    private var emailPill: some View {
        Button {
            go(to: formStep, direction: -1)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "envelope")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Text(email)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "pencil")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: 14))
            .foregroundStyle(WTheme.inkSecondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(WTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
        }
        .buttonStyle(PressableButtonStyle())
    }

    // MARK: - Step: ways in

    /// Sign-in and create-account are two pages of the same sheet: toggling
    /// pushes the whole step content sideways like a native page turn.
    private var emailStep: some View {
        Group {
            emailStepContent
        }
        .id(mode)
        .transition(.push(from: modeSwitchEdge))
        .sensoryFeedback(.impact(weight: .light), trigger: mode == .signIn)
    }

    /// Shown when the app signed the user out because the session expired or
    /// was revoked, so landing back here never feels like a glitch.
    private var sessionExpiredNotice: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.badge.exclamationmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Tone.amber.color)
            Text("You were signed out because your session expired. Sign in to continue.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tone.amber.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.bottom, 14)
    }

    // MARK: - What this server lets the app offer

    /// Unknown until the config answers, so a password is assumed and an emailed code is not.
    private var passwordAvailable: Bool { signInOptions?.emailPasswordAvailable ?? true }
    private var codeAvailable: Bool { signInOptions?.emailCodeAvailable ?? false }
    private var emailFormAvailable: Bool { passwordAvailable || codeAvailable }

    /// Which form an address opens: the emailed code, unless a password is all there is or was used last.
    private var passwordFirst: Bool {
        passwordAvailable && (!codeAvailable || (mode == .signIn && LastSignIn.method == LastSignIn.password))
    }

    /// The pending invitation, only when it belongs to the server configured now.
    private var invitationHere: SessionStore.PendingInvitation? {
        guard let invitation = env.session.pendingInvitation, invitation.origin == APIClient.originKey() else { return nil }
        return invitation
    }

    private var registration: SessionStore.Registration { signInOptions?.registration ?? .open }

    /// A new account can be made from this screen: open signups, or invite-only with this server's invitation.
    private var signUpPossible: Bool {
        switch registration {
        case .open: true
        case .inviteOnly: invitationHere != nil
        case .closed: false
        }
    }

    private var ways: [SignInWay] {
        SignInWayList.ways(providers: providers, options: signInOptions, signingIn: mode == .signIn, email: emailFormAvailable)
    }

    /// With nothing to choose from, the form itself opens first.
    private var listed: Bool { ways.contains { $0 != .email } }

    private var lastWay: SignInWay? {
        guard mode == .signIn, let method = LastSignIn.method else { return nil }
        return ways.first { $0.key == (method == LastSignIn.password ? SignInWay.email.key : method) }
    }

    /// Where the address is typed.
    private var formStep: Step { listed ? .address : .email }

    private var emailStepContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if AppConfig.validServerOrigin == nil {
                invalidServerNotice
            }
            if env.session.wasSignedOutBySession, mode == .signIn {
                sessionExpiredNotice
            }
            if let invitation = env.session.pendingInvitation {
                invitationBanner(invitation)
            }
            if router.awaitingSignIn != nil {
                heldBanner("link", "Sign in or create an account first. The request you opened comes up once you're in.",
                           dropLabel: "Don't open it") { router.dropAwaitingSignIn() }
            }
            FlowTitle(title: modeTitle) { modeToggle }

            if signInOptions?.setupRequired == true {
                setupRequiredNotice
            } else if mode == .signUp, !signUpPossible {
                signUpUnavailableNotice
            } else {
                methods
                if mode == .signUp {
                    termsFootnote.padding(.top, 18)
                }
            }

            if env.session.pendingInvitation == nil, focusedField != .email, signInOptions?.setupRequired != true {
                Button("Have an invitation link?") { showInvitation = true }
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .padding(.top, 8)
                    .disabled(busy)
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: focusedField)
    }

    private var modeTitle: String {
        if mode == .signIn { return "Sign in to \(signInOptions?.brandName ?? "Warmbly")" }
        return invitationHere == nil ? "Create your account" : "Accept your invitation"
    }

    @ViewBuilder
    private var methods: some View {
        if listed {
            SignInWayList(
                ways: ways,
                last: lastWay,
                providers: providers,
                browserHost: signInOptions?.browserHost,
                busy: $busy,
                onError: { message in showError(message) },
                onChallenge: { outcome in handleSocial(outcome) },
                onPasskey: { Task { await signInWithPasskey() } },
                onEmail: {
                    infoMessage = nil
                    go(to: .address)
                }
            )
        } else if emailFormAvailable {
            addressForm
        }
        if !emailFormAvailable, let options = signInOptions {
            noEmailNotice(options, alone: !listed)
                .padding(.top, listed ? 14 : 0)
        }
    }

    /// The switch between signing in and signing up, where the web has it: under the title.
    @ViewBuilder
    private var modeToggle: some View {
        // A closed server has no account to create here, so it is offered only on the way back to sign-in.
        if signInOptions?.setupRequired == true || (mode == .signIn && registration == .closed) {
            Text("Welcome back.").foregroundStyle(WTheme.inkSecondary)
        } else {
            HStack(spacing: 5) {
                Text(mode == .signIn ? "New here?" : "Already have an account?")
                    .foregroundStyle(WTheme.inkSecondary)
                Button(mode == .signIn ? "Create an account" : "Sign in") {
                    modeSwitchEdge = mode == .signIn ? .trailing : .leading
                    errorMessage = nil
                    infoMessage = nil
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.88)) {
                        mode = mode == .signIn ? .signUp : .signIn
                    }
                }
                .foregroundStyle(WTheme.ink)
                .fontWeight(.medium)
                .disabled(busy)
            }
        }
    }

    // MARK: - Step: address

    private var addressStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetTitle(
                mode == .signIn ? "Sign in with email" : "Sign up with email",
                passwordFirst ? "Enter the address for your account." : "We'll email you a 6-digit code. No password needed."
            )
            addressForm
            if mode == .signUp {
                termsFootnote.padding(.top, 14)
            }
        }
        .onAppear { focusedField = .email }
    }

    private var addressForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Work email")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .padding(.bottom, -4)
                .accessibilityHidden(true)
            authField(
                // .username is what AutoFill matches saved passwords against.
                TextField("name@company.com", text: $email)
                    .textContentType(.username)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .email)
                    .submitLabel(.continue)
                    .onSubmit { Task { await continueFromEmail() } },
                focused: focusedField == .email
            )
            .accessibilityLabel("Work email")

            primaryButton("Continue", disabled: !isPlausibleEmail(email)) {
                await continueFromEmail()
            }

            if passwordAvailable, codeAvailable {
                quietButton(passwordFirst ? "Email me a code instead" : "Use a password") {
                    if passwordFirst { Task { await sendEmailCode() } } else { openPassword() }
                }
            }
        }
    }

    // MARK: - Step: no account

    private func noAccountStep(_ proven: ProvenAddress) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetTitle(
                "No account yet",
                "Nobody has signed up with \(email). "
                    + (proven.block?.message ?? "Create an account with it, or use the address you signed up with.")
            )
            VStack(alignment: .leading, spacing: 12) {
                if proven.block == nil {
                    primaryButton("Create account", disabled: false) {
                        await createFromCode(proven)
                    }
                }
                quietButton("Use another email") { useAnotherAddress() }
                if proven.block == nil {
                    termsFootnote
                }
            }
        }
    }

    private func useAnotherAddress() {
        code = ""
        infoMessage = nil
        go(to: formStep, direction: -1)
        focusedField = .email
    }

    // MARK: - Notices

    private func notice(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WTheme.inkSecondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    /// Why there is no email form, and what can be done about it from here.
    @ViewBuilder
    private func noEmailNotice(_ options: SessionStore.SignInOptions, alone: Bool) -> some View {
        let reason = options.passwordLogin || options.emailCode
            ? "This server checks email sign-in with a browser captcha and hasn't turned on App Attest, so this app can't sign in by email here."
            : "Signing in by email is turned off on this server."
        let next = alone
            ? " None of its other sign-in methods can hand back to this app. Check the server address in Settings, or ask the server's administrator how to sign in."
            : ""
        VStack(spacing: 12) {
            notice("info.circle", reason + next)
            if alone {
                serverSettingsButton
            }
        }
    }

    /// The saved address is one an older build accepted but this one can't use; nothing is sent until it is fixed.
    private var invalidServerNotice: some View {
        VStack(spacing: 10) {
            notice("exclamationmark.triangle", "The saved server address can't be used. Fix it in Settings, or go back to Warmbly Cloud.")
            HStack(spacing: 10) {
                serverSettingsButton
                Button {
                    AppConfig.serverOrigin = AppConfig.cloudOrigin
                    serverChanged()
                } label: {
                    Text("Use Warmbly Cloud")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 48)
                        .background(WTheme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(busy)
            }
        }
        .padding(.bottom, 14)
    }

    private var serverSettingsButton: some View {
        Button {
            openSettings()
        } label: {
            Label("Server settings", systemImage: "gearshape")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 48)
                .background(WTheme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(busy)
    }

    /// A server with no accounts is set up by its operator first, which is not something this app does.
    private var setupRequiredNotice: some View {
        VStack(spacing: 12) {
            notice("wrench.and.screwdriver", "This server has no accounts yet. Its operator finishes first-time setup in a browser on the server's own setup page; after that, you can sign in here.")
            serverSettingsButton
        }
    }

    private var signUpUnavailableNotice: some View {
        VStack(spacing: 12) {
            if registration == .inviteOnly {
                notice("envelope.badge", "This server creates accounts only from an invitation. Open the invitation email on this device, or paste its link below. If you already have an account, sign in instead.")
            } else {
                notice("lock", "This server doesn't take new sign-ups. Ask its administrator for an account. If you already have one, sign in instead.")
            }
        }
    }

    private func invitationBanner(_ invitation: SessionStore.PendingInvitation) -> some View {
        heldBanner(
            "envelope.open.fill",
            invitation.origin == APIClient.originKey()
                ? "You'll join \(invitation.organizationName) once you're in. Use \(invitation.email)."
                : "The invitation to \(invitation.organizationName) belongs to another server, so it won't be used here.",
            dropLabel: "Don't join \(invitation.organizationName)"
        ) { env.session.pendingInvitation = nil }
    }

    /// Something they opened before signing in, kept until they're in.
    private func heldBanner(_ symbol: String, _ text: String, dropLabel: String, drop: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WTheme.accent)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                withAnimation(.snappy) { drop() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(width: 26, height: 26)
                    .background(WTheme.fill, in: Circle())
            }
            .buttonStyle(TapScaleStyle())
            .accessibilityLabel(dropLabel)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.bottom, 14)
    }

    private func acceptInvitationLink(_ invitation: SessionStore.PendingInvitation) {
        env.session.pendingInvitation = invitation
        applyInvitation(invitation)
    }

    /// Puts an invitation's address on screen and opens the mode it needs; recorded first, so it runs once per invitation.
    private func applyInvitation(_ invitation: SessionStore.PendingInvitation) {
        appliedInvitation = invitation
        email = invitation.email
        password = ""
        // A server that only takes invited signups opens on account creation; unknown until its options load.
        invitationAwaitsOptions = false
        if signInOptions?.registration == .inviteOnly {
            modeSwitchEdge = .trailing
            mode = .signUp
        }
        invitationAwaitsOptions = signInOptions == nil
        go(to: .email, direction: -1)
    }

    /// A routed invitation (already looked up and chosen) for the server configured now, applied once and never mid-request.
    private func syncPendingInvitation() {
        guard let invitation = env.session.pendingInvitation else {
            appliedInvitation = nil
            invitationAwaitsOptions = false
            return
        }
        guard invitation != appliedInvitation, !busy, invitation.origin == APIClient.originKey() else { return }
        applyInvitation(invitation)
    }

    /// The registration policy arrived after the invitation was shown: open sign-up once if it needs it.
    private func settleInvitationMode() {
        guard invitationAwaitsOptions else { return }
        invitationAwaitsOptions = false
        guard let invitation = appliedInvitation, invitation == env.session.pendingInvitation, step == .email,
              signInOptions?.registration == .inviteOnly, mode == .signIn else { return }
        modeSwitchEdge = .trailing
        mode = .signUp
    }

    private func signInWithPasskey() async {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        infoMessage = nil
        do {
            // The challenge, assertion and token all stay with the server the sign-in began on.
            let tag = await env.session.flowStart()
            try await env.session.onServer(tag) { try await env.session.signInWithPasskey(passkeyCeremony) }
            LastSignIn.remember(SignInWay.passkey.key)
        } catch PasskeyCeremony.Failure.cancelled {
            // Closing the passkey sheet is not an error worth surfacing.
        } catch {
            showError((error as? APIError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func passwordWasReset() {
        password = ""
        code = ""
        infoMessage = nil
        mode = .signIn
        go(to: .password, direction: -1)
        withAnimation(.easeOut(duration: 0.2)) {
            infoMessage = "Password changed. Sign in with your new password."
        }
    }

    private func continueFromEmail() async {
        if passwordFirst { openPassword() } else { await sendEmailCode() }
    }

    private var canContinue: Bool {
        isPlausibleEmail(email) && (mode == .signIn || signUpPossible)
    }

    private func openPassword() {
        guard isPlausibleEmail(email) else { return showError("Enter your email address first.") }
        guard passwordAvailable, canContinue else { return }
        password = ""
        infoMessage = nil
        go(to: .password)
    }

    /// Seconds before an emailed sign-in code can be sent again.
    private static let emailCodeWait = 30

    private func sendEmailCode() async {
        guard !busy else { return }
        guard isPlausibleEmail(email) else { return showError("Enter your email address first.") }
        guard codeAvailable, canContinue else { return }
        let asked = step, address = email
        await run {
            let session = try await env.session.startEmailSignIn(email: address)
            // The code went to the address sent, so an edited one starts over.
            guard step == asked, email == address else { return }
            codeKind = .email
            code = ""
            codeRetryable = false
            infoMessage = nil
            resendRemaining = Self.emailCodeWait
            go(to: .verify(session: session))
        }
    }

    // MARK: - Step: password

    private var passwordStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetTitle(
                mode == .signIn ? "Enter your password" : "Choose a password",
                mode == .signIn ? "Use the password for this account." : "At least 8 characters. Make it strong."
            )

            VStack(spacing: 12) {
                HStack {
                    emailPill
                    Spacer()
                }
                .background(autofillUsername)

                authField(
                    SecureField("Password", text: $password)
                        .textContentType(mode == .signIn ? .password : .newPassword)
                        .focused($focusedField, equals: .password)
                        .submitLabel(.go)
                        .onSubmit { Task { await submitCredentials() } },
                    focused: focusedField == .password
                )

                if mode == .signUp, !password.isEmpty {
                    PasswordStrengthBar(password: password)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                primaryButton(
                    mode == .signIn ? "Sign in" : "Create account",
                    disabled: password.count < (mode == .signIn ? 1 : 8)
                ) {
                    await submitCredentials()
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: password.isEmpty)

            VStack(alignment: .leading, spacing: 0) {
                if mode == .signIn {
                    quietButton("Forgot password?") { Task { await submitReset() } }
                }
                if codeAvailable {
                    quietButton("Email me a code instead") { Task { await sendEmailCode() } }
                }
                if mode == .signUp {
                    termsFootnote.padding(.top, 6)
                }
            }
            .padding(.top, 10)
        }
        .onAppear { focusedField = .password }
    }

    /// The address again, invisible, beside a password field on its own page:
    /// AutoFill needs a username field there to fill and save the right account.
    private var autofillUsername: some View {
        TextField("", text: $email)
            .textContentType(.username)
            .foregroundStyle(.clear)
            .frame(width: 1, height: 1)
            .clipped()
            .opacity(0.01)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    // MARK: - Step: choose a password after an issued one

    /// Why the save button is off, once there is enough typed to say.
    private var newPasswordProblem: String? {
        if newPassword.count < 8 { return nil }
        if newPassword == password { return "Choose a password different from the one you were given." }
        if !confirmPassword.isEmpty, confirmPassword != newPassword { return "The passwords don't match." }
        return nil
    }

    private var newPasswordReady: Bool {
        newPassword.count >= 8 && newPassword != password && confirmPassword == newPassword
    }

    private var newPasswordStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetTitle(
                "Choose your password",
                "You signed in with a temporary password. Choose your own to finish signing in. At least 8 characters."
            )

            VStack(spacing: 12) {
                HStack {
                    emailPill
                    Spacer()
                }
                .background(autofillUsername)

                authField(
                    SecureField("New password", text: $newPassword)
                        .textContentType(.newPassword)
                        .focused($focusedField, equals: .newPassword)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .confirmPassword },
                    focused: focusedField == .newPassword
                )

                if !newPassword.isEmpty {
                    PasswordStrengthBar(password: newPassword)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                authField(
                    SecureField("Confirm password", text: $confirmPassword)
                        .textContentType(.newPassword)
                        .focused($focusedField, equals: .confirmPassword)
                        .submitLabel(.go)
                        .onSubmit { Task { await submitNewPassword() } },
                    focused: focusedField == .confirmPassword
                )

                if let newPasswordProblem {
                    Text(newPasswordProblem)
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.opacity)
                }

                primaryButton("Save and sign in", disabled: !newPasswordReady) {
                    await submitNewPassword()
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: newPassword.isEmpty)
            .animation(.easeOut(duration: 0.18), value: newPasswordProblem)
        }
        .onAppear { focusedField = .newPassword }
    }

    // MARK: - Step: link a provider to a password account

    private func providerName(_ provider: String) -> String {
        switch provider {
        case "google": "Google"
        case "apple": "Apple"
        default: "single sign-on"
        }
    }

    private func linkStep(_ challenge: SSOLinkChallenge) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetTitle(
                "Confirm it's you",
                "This address already has a Warmbly account. Enter its password to add \(providerName(challenge.provider)) sign-in to it."
            )

            VStack(spacing: 12) {
                HStack {
                    Text(challenge.email)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .font(.system(size: 14))
                        .foregroundStyle(WTheme.inkSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(WTheme.surface, in: Capsule())
                        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                    Spacer()
                }
                .background(autofillUsername)

                authField(
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .focused($focusedField, equals: .password)
                        .submitLabel(.go)
                        .onSubmit { Task { await submitLink() } },
                    focused: focusedField == .password
                )

                primaryButton("Link and sign in", disabled: password.isEmpty) {
                    await submitLink()
                }
            }
        }
        .onAppear { focusedField = .password }
    }

    /// The terms and privacy pages this server publishes; Warmbly's own only on Warmbly Cloud.
    private var legalLinks: (terms: URL?, privacy: URL?) {
        let options = signInOptions
        let cloud = options.map { !$0.selfHosted } ?? (APIClient.originKey() == AppConfig.cloudOrigin.lowercased())
        return (
            options?.termsURL ?? (cloud ? URL(string: "https://warmbly.com/terms") : nil),
            options?.privacyURL ?? (cloud ? URL(string: "https://warmbly.com/privacy") : nil)
        )
    }

    @ViewBuilder
    private var termsFootnote: some View {
        let links = legalLinks
        if links.terms != nil || links.privacy != nil {
            Text(Self.termsText(terms: links.terms, privacy: links.privacy))
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkSecondary)
                .tint(WTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func termsText(terms: URL?, privacy: URL?) -> AttributedString {
        func link(_ title: String, _ url: URL) -> AttributedString {
            var text = AttributedString(title)
            text.link = url
            text.underlineStyle = .single
            return text
        }
        var text = AttributedString("By creating an account you agree to the ")
        if let terms { text += link("Terms of Service", terms) }
        if terms != nil, privacy != nil { text += AttributedString(" and ") }
        if let privacy { text += link("Privacy Policy", privacy) }
        return text + AttributedString(".")
    }

    // MARK: - Step: verify (emailed code)

    private var verifyStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetTitle("Check your email", "Enter the 6-digit code we sent to \(email).")

            if signInOptions?.mailDelivers == false {
                notice("doc.text.magnifyingglass", "This server has no mail transport set up, so the code was written to its backend logs instead of being emailed. Ask the server's operator for it.")
                    .padding(.bottom, 16)
            }

            VStack(alignment: .leading, spacing: 16) {
                // Above the code, because the last digit submits it.
                if case let .verify(session) = step, offersRememberDevice(session) {
                    rememberDeviceToggle
                }

                OTPCodeField(code: $code) { complete in
                    codeRetryable = false
                    Task { await submitEmailCode(complete) }
                }

                if codeRetryable, code.count == 6, !busy {
                    primaryButton("Try again", disabled: false) {
                        await submitEmailCode(code)
                    }
                    .transition(.opacity)
                }

                HStack(spacing: 22) {
                    if busy {
                        ProgressView()
                    } else if resendRemaining > 0 {
                        Text("Send again in \(resendRemaining)s")
                            .font(.system(size: 15))
                            .foregroundStyle(WTheme.inkTertiary)
                            .monospacedDigit()
                            .contentTransition(.numericText(countsDown: true))
                    } else {
                        quietButton("Send again") { Task { await resendCode() } }
                    }
                    if codeKind == .email {
                        quietButton("Change email") { useAnotherAddress() }
                    }
                }
                .frame(minHeight: 44)
            }
        }
    }

    /// Only a password sign-in's code, on the server it came from, where that server remembers devices.
    private func offersRememberDevice(_ session: String) -> Bool {
        mode == .signIn && codeKind == .login
            && signInOptions?.loginCode == "new_device"
            && env.session.canRememberDevice(codeSession: session)
    }

    private var rememberDeviceToggle: some View {
        Toggle(isOn: $rememberDevice) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Remember this device for 30 days")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(WTheme.ink)
                Text("Skips the emailed code here. Your password and two-factor check still apply.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .tint(WTheme.accent)
        .disabled(busy)
    }

    // MARK: - Step: 2FA

    private var twoFAStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetTitle(
                "Two-factor authentication",
                useRecovery ? "Enter one of your recovery codes." : "Enter the code from your authenticator app."
            )

            VStack(alignment: .leading, spacing: 12) {
                if useRecovery {
                    authField(
                        TextField("xxxxx-xxxxx", text: $recoveryCode)
                            .font(.system(size: 18, design: .monospaced))
                            .multilineTextAlignment(.center)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .recovery)
                            .submitLabel(.go)
                            .onSubmit { Task { await submitTwoFA(recoveryCode) } },
                        focused: focusedField == .recovery
                    )
                    primaryButton("Verify", disabled: recoveryCode.trimmingCharacters(in: .whitespaces).isEmpty) {
                        await submitTwoFA(recoveryCode)
                    }
                } else {
                    OTPCodeField(code: $code) { complete in
                        Task { await submitTwoFA(complete) }
                    }
                    if busy { ProgressView() }
                }

                quietButton(useRecovery ? "Use your authenticator app" : "Use a recovery code") {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                        useRecovery.toggle()
                        code = ""
                        recoveryCode = ""
                        errorMessage = nil
                    }
                }

                if signInOptions?.passkeys == true {
                    quietButton("Use a passkey instead") { Task { await signInWithPasskey() } }
                }
            }
        }
    }

    // MARK: - Step: reset sent

    private var resetSentStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetTitle("Reset link sent", "If an account exists for \(email), a reset link is on its way. Complete the reset from the email, then sign in with your new password.")

            VStack(alignment: .leading, spacing: 10) {
                primaryButton("I have the link", disabled: false) {
                    showResetLink = true
                }
                quietButton("Back to sign in") { restart() }
            }
        }
    }

    // MARK: - Actions

    private func openSettings() {
        // A request in flight is answered by the server it was sent to.
        guard !busy else { return }
        originBeforeSettings = AppConfig.serverOrigin
        showServerConfig = true
    }

    private func settingsClosed() {
        guard AppConfig.originKey(AppConfig.serverOrigin) != AppConfig.originKey(originBeforeSettings) else {
            providersGeneration += 1
            return
        }
        serverChanged()
    }

    /// The server changed: its options are read again, and nothing issued by the last one stays on screen.
    private func serverChanged() {
        providersGeneration += 1
        originBeforeSettings = AppConfig.serverOrigin
        // An invitation opened for another server is dismissed rather than kept waiting.
        if let invitation = env.session.pendingInvitation, invitation.origin != APIClient.originKey() {
            env.session.pendingInvitation = nil
        }
        invitationAwaitsOptions = false
        // Codes, challenges and passwords belong to the server that issued them.
        switch step {
        case .email, .address, .password, .resetSent:
            break
        default:
            password = ""
            newPassword = ""
            confirmPassword = ""
            restart()
        }
    }

    private func restart() {
        code = ""
        recoveryCode = ""
        useRecovery = false
        codeKind = .login
        rememberDevice = false
        codeRetryable = false
        infoMessage = nil
        go(to: .email, direction: -1)
    }

    private func showError(_ message: String) {
        withAnimation(.easeOut(duration: 0.2)) {
            errorMessage = message
            infoMessage = nil
        }
        errorPulse += 1
    }

    /// Returns the error shown, if any.
    @discardableResult
    private func run(_ work: () async throws -> Void) async -> Error? {
        busy = true
        errorMessage = nil
        var failure: Error?
        do {
            try await work()
        } catch {
            failure = error
            showError((error as? APIError)?.errorDescription ?? error.localizedDescription)
        }
        busy = false
        return failure
    }

    /// Nothing was decided about the code (offline, throttled or a server failure), so the same code can be sent again.
    private static func retryable(_ error: Error) -> Bool {
        switch error as? APIError {
        case .network, .rateLimited: return true
        case let .server(status, _): return status >= 500
        default: return false
        }
    }

    private func submitCredentials() async {
        guard !busy, password.count >= (mode == .signIn ? 1 : 8), mode == .signIn || signUpPossible else { return }
        await run {
            switch mode {
            case .signIn:
                try await signInWithPassword()
            case .signUp:
                codeKind = .register
                switch try await env.session.startRegister(email: email, password: password) {
                case .loggedIn:
                    LastSignIn.remember(LastSignIn.password)
                case .created:
                    try await signInWithPassword()
                case let .needsCode(session):
                    showCode(session)
                }
            }
        }
    }

    /// A deployment can sign someone in without emailing a code, so the first call may already be the whole login.
    private func signInWithPassword(codeNote: String? = nil) async throws {
        codeKind = .login
        let outcome = try await env.session.startLogin(email: email, password: password)
        LastSignIn.remember(LastSignIn.password)
        switch outcome {
        case .loggedIn:
            return
        case let .needsTwoFA(pendingToken):
            code = ""
            go(to: .twoFA(pendingToken: pendingToken))
        case let .needsCode(session):
            showCode(session, note: codeNote)
        case let .needsNewPassword(pendingToken):
            showNewPassword(pendingToken)
        }
    }

    private func showCode(_ session: String, note: String? = nil) {
        code = ""
        resendRemaining = 60
        withAnimation(.easeOut(duration: 0.2)) { infoMessage = note }
        go(to: .verify(session: session))
    }

    private func submitEmailCode(_ submitted: String) async {
        guard case let .verify(session) = step, !busy else { return }
        codeRetryable = false
        let kind = codeKind
        let failure = await run {
            switch kind {
            case .email:
                try await finishEmailSignIn(session: session, code: submitted, create: mode == .signUp)
            case .register:
                switch try await env.session.confirmRegister(session: session, code: submitted) {
                case .loggedIn:
                    LastSignIn.remember(LastSignIn.password)
                case .created, .needsCode:
                    try await signInWithPassword(codeNote: "Account created. We emailed you a sign-in code.")
                }
            case .login:
                let remember = rememberDevice && offersRememberDevice(session)
                let outcome = try await env.session.confirmLogin(session: session, code: submitted, rememberDevice: remember)
                if case let .needsTwoFA(pendingToken) = outcome {
                    code = ""
                    go(to: .twoFA(pendingToken: pendingToken))
                }
            }
        }
        guard let failure, step == .verify(session: session) else { return }
        // A refused code is cleared for the next one; a code nobody judged is kept for "Try again".
        if Self.retryable(failure), kind != .register, submitted.count == 6 {
            codeRetryable = true
        } else {
            code = ""
        }
    }

    /// Completes an emailed code. An address with no account is asked about first, unless this is already a sign-up.
    private func finishEmailSignIn(session: String, code submitted: String, create: Bool) async throws {
        do {
            switch try await env.session.verifyEmailSignIn(session: session, code: submitted, create: create) {
            case .loggedIn:
                LastSignIn.remember(SignInWay.email.key)
            case let .needsTwoFA(pendingToken):
                LastSignIn.remember(SignInWay.email.key)
                code = ""
                go(to: .twoFA(pendingToken: pendingToken))
            case .createdSignedOut:
                code = ""
                mode = .signIn
                go(to: formStep, direction: -1)
                withAnimation(.easeOut(duration: 0.2)) { infoMessage = "Account created. Sign in to continue." }
            }
        } catch let error as APIError {
            let refusal = error.code ?? ""
            let block = SignUpBlock(rawValue: refusal)
            if refusal == "no_account" || block != nil {
                infoMessage = nil
                go(to: .noAccount(ProvenAddress(session: session, code: submitted, block: block)))
            } else if refusal == "password_change_required", passwordAvailable {
                // An issued password is replaced through the password sign-in.
                mode = .signIn
                password = ""
                go(to: .password)
                throw error
            } else {
                throw error
            }
        }
    }

    private func createFromCode(_ proven: ProvenAddress) async {
        guard !busy, step == .noAccount(proven) else { return }
        await run {
            try await finishEmailSignIn(session: proven.session, code: proven.code, create: true)
        }
    }

    private func resendCode() async {
        guard case .verify = step else { return }
        await run {
            let session: String
            switch codeKind {
            case .email:
                session = try await env.session.startEmailSignIn(email: email)
            case .register:
                guard case let .needsCode(next) = try await env.session.startRegister(email: email, password: password) else { return }
                session = next
            case .login:
                // Anything else means the retry resolved the login outright; nothing to resend.
                guard case let .needsCode(next) = try await env.session.startLogin(email: email, password: password) else { return }
                session = next
            }
            code = ""
            resendRemaining = codeKind == .email ? Self.emailCodeWait : 60
            step = .verify(session: session)
            withAnimation(.easeOut(duration: 0.2)) {
                infoMessage = "We sent a new code."
            }
        }
    }

    private func submitTwoFA(_ submitted: String) async {
        guard case let .twoFA(pendingToken) = step, !busy else { return }
        await run {
            try await env.session.verifyTwoFA(pendingToken: pendingToken, code: submitted.trimmingCharacters(in: .whitespaces))
        }
        if errorMessage != nil { code = "" }
    }

    private func showNewPassword(_ pendingToken: String) {
        unconfirmedPassword = nil
        newPassword = ""
        confirmPassword = ""
        infoMessage = nil
        go(to: .newPassword(pendingToken: pendingToken))
    }

    private func submitNewPassword() async {
        guard case let .newPassword(pendingToken) = step, !busy, newPasswordReady else { return }
        let chosen = newPassword
        var expired = false
        await run {
            do {
                let outcome = try await env.session.chooseInitialPassword(pendingToken: pendingToken, password: chosen)
                guard step == .newPassword(pendingToken: pendingToken) else { return }
                // A resent code signs in again, now with the chosen password.
                password = chosen
                unconfirmedPassword = nil
                newPassword = ""
                confirmPassword = ""
                switch outcome {
                case .loggedIn:
                    return
                case let .needsTwoFA(pending):
                    code = ""
                    go(to: .twoFA(pendingToken: pending))
                case let .needsCode(session):
                    code = ""
                    resendRemaining = 60
                    withAnimation(.easeOut(duration: 0.2)) {
                        infoMessage = "Password saved. We emailed you a sign-in code."
                    }
                    go(to: .verify(session: session))
                case let .needsNewPassword(pending):
                    showNewPassword(pending)
                }
            } catch {
                guard step == .newPassword(pendingToken: pendingToken) else { return }
                expired = (error as? APIError)?.code == "password_change_expired"
                if !expired, !Self.refusedBeforeSaving(error) { unconfirmedPassword = chosen }
                throw error
            }
        }
        // The challenge is spent, expired or voided by a reissue: only a new sign-in continues.
        if expired, step == .newPassword(pendingToken: pendingToken) {
            let message = errorMessage
            newPassword = ""
            confirmPassword = ""
            if let saved = unconfirmedPassword {
                // An earlier attempt may have saved it before its answer was lost.
                unconfirmedPassword = nil
                password = saved
                go(to: .password, direction: -1)
                withAnimation(.easeOut(duration: 0.2)) {
                    infoMessage = "Your new password may already be saved, so it is filled in. Continue with it, or enter the password you were given if it is refused."
                }
            } else {
                password = ""
                go(to: .password, direction: -1)
                if let message { showError(message) }
            }
        }
    }

    /// A refusal the server gives before it writes the password, so the issued one still stands.
    private static func refusedBeforeSaving(_ error: Error) -> Bool {
        guard let code = (error as? APIError)?.code else { return false }
        return ["password_reused", "password_breached", "sessions_not_ended"].contains(code)
    }

    private func handleSocial(_ outcome: SocialOutcome) {
        switch outcome {
        case .loggedIn:
            return
        case let .needsTwoFA(pendingToken):
            code = ""
            go(to: .twoFA(pendingToken: pendingToken))
        case let .needsLink(challenge):
            email = challenge.email
            password = ""
            go(to: .link(challenge))
        }
    }

    private func submitLink() async {
        guard case let .link(challenge) = step, !busy, !password.isEmpty else { return }
        var expired = false
        await run {
            do {
                let outcome = try await env.session.confirmSSOLink(pendingToken: challenge.pendingToken, password: password)
                // Back may have abandoned this attempt while it was in flight.
                guard step == .link(challenge) else { return }
                handleSocial(outcome)
            } catch {
                guard step == .link(challenge) else { return }
                expired = (error as? APIError)?.code == "sso_link_expired"
                throw error
            }
        }
        // The challenge is spent, so the form can only fail from here.
        if expired, step == .link(challenge) {
            let message = errorMessage
            restart()
            if let message { showError(message) }
        }
    }

    private func submitReset() async {
        guard isPlausibleEmail(email) else {
            showError("Enter your email address first.")
            return
        }
        await run {
            try await env.session.requestPasswordReset(email: email)
            go(to: .resetSent)
        }
    }

    private func isPlausibleEmail(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard let at = trimmed.firstIndex(of: "@"), at != trimmed.startIndex else { return false }
        let domain = trimmed[trimmed.index(after: at)...]
        return domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".")
    }
}

// MARK: - Button press feel

/// Springy scale-down on press, shared by every tappable in the auth flow.
struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

// MARK: - Password strength

/// Lightweight local strength meter (the server only enforces the 8-char
/// minimum; this is guidance, not a gate).
struct PasswordStrengthBar: View {
    let password: String

    private var assessment: (score: Int, label: String, color: Color) {
        var score = 0
        if password.count >= 8 { score += 1 }
        if password.count >= 12 { score += 1 }
        var classes = 0
        if password.contains(where: \.isLowercase) { classes += 1 }
        if password.contains(where: \.isUppercase) { classes += 1 }
        if password.contains(where: \.isNumber) { classes += 1 }
        if password.contains(where: { !$0.isLetter && !$0.isNumber }) { classes += 1 }
        if classes >= 2 { score += 1 }
        if classes >= 3, password.count >= 10 { score += 1 }

        switch score {
        case 0 ... 1: return (max(score, 1), "Weak", WTheme.negative)
        case 2: return (2, "Fair", WTheme.warning)
        case 3: return (3, "Good", WTheme.info)
        default: return (4, "Strong", WTheme.positive)
        }
    }

    var body: some View {
        let result = assessment
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(.secondarySystemBackground))
                    Capsule()
                        .fill(result.color)
                        .frame(width: proxy.size.width * CGFloat(result.score) / 4)
                        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: result.score)
                }
            }
            .frame(height: 5)

            Text("\(result.label) password")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Brand backdrop

/// The app's sky photo, drifting slowly. Content on it uses `WTheme.onSky`.
struct SkyBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    @State private var drift = false

    var body: some View {
        GeometryReader { proxy in
            Image("SheerSky")
                .resizable()
                .scaledToFill()
                .frame(width: proxy.size.width * 1.12, height: proxy.size.height)
                .offset(x: proxy.size.width * (drift ? -0.1 : -0.02))
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
                .clipped()
                .overlay { veil }
        }
        .ignoresSafeArea()
        .onAppear {
            withAnimation(.easeInOut(duration: 14).repeatForever(autoreverses: true)) {
                drift = true
            }
        }
    }

    /// Keeps ink readable on the folds.
    private var veil: some View {
        let edge: Color = scheme == .dark ? .black : .white
        let stops: [Double] = scheme == .dark ? [0.2, 0, 0.12] : [0.42, 0.08, 0.3]
        return LinearGradient(
            colors: [edge.opacity(stops[0]), edge.opacity(stops[1]), edge.opacity(stops[2]), WTheme.canvas],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

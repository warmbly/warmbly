import SwiftUI

/// Post-signup questionnaire (mirrors the web's /onboarding gate) wearing the
/// same air as the sign-in screen: the sky with its flight ambience and a
/// step badge up top, a full-bleed white sheet with the questions below.
/// Name and referral source are required, persona and team size optional.
/// Runs before org resolution so the profile is complete on first entry.
struct OnboardingFlowView: View {
    private enum Page: Int, CaseIterable {
        case name, referral, role, teamSize

        var icon: String {
            switch self {
            case .name: "person.fill"
            case .referral: "sparkles"
            case .role: "briefcase.fill"
            case .teamSize: "person.3.fill"
            }
        }

        var skyLabel: String {
            switch self {
            case .name: "Introduce yourself"
            case .referral: "How you found us"
            case .role: "What you do"
            case .teamSize: "Your team"
            }
        }
    }

    @Environment(AppEnvironment.self) private var env

    @State private var page = Page.name
    @State private var direction = 1.0
    @State private var firstName = ""
    @State private var lastName = ""
    @State private var workspaceName = ""
    @State private var referralSource: String?
    @State private var role: String?
    @State private var teamSize: String?
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var errorPulse = 0

    @FocusState private var focusedName: NameField?
    private enum NameField { case first, last, workspace }

    private static let referralOptions: [(value: String, label: String, icon: String)] = [
        ("google", "Google search", "magnifyingglass"),
        ("chatgpt", "ChatGPT", "sparkle.magnifyingglass"),
        ("ai", "Another AI", "sparkles.rectangle.stack"),
        ("friend", "A friend", "person.wave.2"),
        ("linkedin", "LinkedIn", "briefcase"),
        ("youtube", "YouTube", "play.rectangle"),
        ("x", "X (Twitter)", "at"),
        ("reddit", "Reddit", "bubble.left.and.bubble.right"),
        ("facebook", "Facebook", "person.2"),
        ("github", "GitHub", "chevron.left.forwardslash.chevron.right"),
        ("article", "Blog or article", "doc.text"),
        ("other", "Somewhere else", "sparkles"),
    ]

    private static let roleOptions: [(value: String, label: String, icon: String)] = [
        ("founder", "Founder", "flag"),
        ("sales", "Sales", "chart.line.uptrend.xyaxis"),
        ("marketing", "Marketing", "megaphone"),
        ("agency", "Agency", "building.2"),
        ("recruiter", "Recruiter", "person.badge.plus"),
        ("other", "Something else", "ellipsis.circle"),
    ]

    private static let teamSizeOptions: [(value: String, label: String)] = [
        ("just_me", "Just me"),
        ("2-10", "2 to 10"),
        ("11-50", "11 to 50"),
        ("51-200", "51 to 200"),
        ("200+", "200+"),
    ]

    var body: some View {
        ZStack(alignment: .bottom) {
            SkyBackdrop()
            VStack(spacing: 0) {
                topBar
                skyArea
                sheet
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: page)
        .sensoryFeedback(.error, trigger: errorPulse)
        .onAppear {
            prefillName()
            #if DEBUG
            // Scripted runs can open a later page (WARMBLY_DEBUG_ONBOARDING) to see it.
            switch ProcessInfo.processInfo.environment["WARMBLY_DEBUG_ONBOARDING"] {
            case "referral": page = .referral
            case "role": page = .role
            case "team": page = .teamSize
            default: break
            }
            #endif
        }
    }

    private var pageTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: direction > 0 ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: direction > 0 ? .leading : .trailing).combined(with: .opacity)
        )
    }

    // MARK: - Sky chrome

    private var topBar: some View {
        FlowTopBar(
            onBack: page == .name ? nil : { goBack() },
            progress: (page.rawValue, Page.allCases.count)
        ) {
            FlowSkyPill(title: "Sign out") {
                Task { await env.session.logout() }
            }
        }
    }

    /// The sky between the top bar and the sheet: the page's icon and name
    /// when there is room, plain sky while the keyboard is up.
    private var skyArea: some View {
        FlowSkyStage(icon: page.icon, title: page.skyLabel) { focusedName = nil }
            .frame(maxWidth: .infinity, minHeight: 88, maxHeight: .infinity)
    }

    private var sheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Always a ScrollView: ViewThatFits swaps identities when the
            // keyboard shrinks the space, which destroys the focused field.
            ScrollView {
                pageContent
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)

            footer
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // The tail below keeps the sheet sealed to the screen edge even
            // mid-animation while the keyboard moves.
            UnevenRoundedRectangle(cornerRadii: .init(topLeading: 36, topTrailing: 36))
                .fill(WTheme.canvas
                    .shadow(.drop(color: Color(hex: 0x0F172A).opacity(0.28), radius: 34, y: -6)))
                .overlay(
                    UnevenRoundedRectangle(cornerRadii: .init(topLeading: 36, topTrailing: 36))
                        .stroke(WTheme.sheetEdge, lineWidth: 1)
                )
                .padding(.bottom, -600)
                .ignoresSafeArea()
        }
        .geometryGroup()
        // The sheet wins the height negotiation: it takes what its page
        // needs and the sky absorbs the rest, so options never hide behind
        // the Continue button.
        .layoutPriority(1)
    }

    private var pageContent: some View {
        Group {
            switch page {
            case .name: namePage
            case .referral: referralPage
            case .role: rolePage
            case .teamSize: teamSizePage
            }
        }
        .padding(.top, 30)
        .padding(.bottom, 8)
        .transition(pageTransition)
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
                Task { await advance() }
            } label: {
                Group {
                    if busy {
                        ProgressView().tint(WTheme.inkInverse)
                    } else {
                        HStack(spacing: 8) {
                            Text(page == .teamSize ? "Enter Warmbly" : "Continue")
                            if page == .teamSize {
                                Image(systemName: "paperplane.fill")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                        }
                    }
                }
                .font(.system(size: 16.5, weight: .medium))
                .foregroundStyle(!canAdvance && !busy ? WTheme.inkTertiary : WTheme.inkInverse)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background(!canAdvance && !busy ? WTheme.fill : WTheme.ink, in: Capsule())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(busy || !canAdvance)
            .animation(.easeOut(duration: 0.18), value: canAdvance)

            if page == .role || page == .teamSize {
                Button("Skip for now") {
                    if page == .role { role = nil } else { teamSize = nil }
                    Task { await advance(skipping: true) }
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .disabled(busy)
                .transition(.opacity)
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 14)
        .animation(.easeOut(duration: 0.2), value: page)
        .animation(.easeOut(duration: 0.2), value: errorMessage != nil)
    }

    // MARK: - Pages

    private func pageTitle(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .displayFont(32)
                .foregroundStyle(WTheme.ink)
            Text(subtitle)
                .font(.system(size: 15.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 22)
    }

    private var namePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle("Welcome", ownedWorkspace == nil ? "What should your team call you?" : "Your name, and a name for your team's workspace.")

            VStack(spacing: 12) {
                // Side by side, so the workspace field stays above the keyboard.
                HStack(spacing: 12) {
                    nameField("First name", text: $firstName, contentType: .givenName, field: .first) {
                        focusedName = .last
                    }
                    nameField("Last name", text: $lastName, contentType: .familyName, field: .last) {
                        if ownedWorkspace != nil { focusedName = .workspace } else { Task { await advance() } }
                    }
                }
                if ownedWorkspace != nil {
                    VStack(alignment: .leading, spacing: 7) {
                        // Usually prefilled, so the placeholder alone would not say what it is.
                        Text("Workspace name")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(WTheme.inkSecondary)
                            .accessibilityHidden(true)
                        nameField("Acme Inc.", text: $workspaceName, contentType: .organizationName, field: .workspace) {
                            Task { await advance() }
                        }
                        .accessibilityLabel("Workspace name")
                    }
                    .padding(.top, 2)
                }
            }
        }
        .onAppear {
            if firstName.isEmpty { focusedName = .first }
        }
    }

    private func nameField(
        _ placeholder: String,
        text: Binding<String>,
        contentType: UITextContentType,
        field: NameField,
        onSubmit: @escaping () -> Void
    ) -> some View {
        TextField(placeholder, text: text)
            .textContentType(contentType)
            .focused($focusedName, equals: field)
            .submitLabel(field == .workspace || (field == .last && ownedWorkspace == nil) ? .continue : .next)
            .onSubmit(onSubmit)
            .font(.system(size: 16.5))
            .padding(.horizontal, 16)
            .frame(height: 56)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 17))
            .overlay(
                RoundedRectangle(cornerRadius: 17)
                    .strokeBorder(focusedName == field ? WTheme.accent : .clear, lineWidth: 1.8)
            )
            .animation(.easeOut(duration: 0.18), value: focusedName)
    }

    private var referralPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle("How did you hear about us?", "One tap. It helps us know where to show up.")
            optionGrid(Self.referralOptions, selection: $referralSource, compact: true)
        }
    }

    private var rolePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle("What best describes you?", "Optional. It tunes the tips you'll see.")
            optionGrid(Self.roleOptions, selection: $role)
        }
    }

    private var teamSizePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle("How big is your team?", "Optional. Helps us right-size recommendations.")

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(Self.teamSizeOptions, id: \.value) { option in
                    sizeChip(option.label, selected: teamSize == option.value) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                            teamSize = teamSize == option.value ? nil : option.value
                        }
                    }
                }
            }
        }
    }

    /// Two-column icon tiles with a springy check badge; tapping again
    /// deselects. `compact` puts the icon beside the label, for long lists.
    private func optionGrid(
        _ options: [(value: String, label: String, icon: String)],
        selection: Binding<String?>,
        compact: Bool = false
    ) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: compact ? 10 : 12) {
            ForEach(options, id: \.value) { option in
                optionTile(option, selected: selection.wrappedValue == option.value, compact: compact) {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                        selection.wrappedValue = selection.wrappedValue == option.value ? nil : option.value
                    }
                }
            }
        }
    }

    private func optionTile(
        _ option: (value: String, label: String, icon: String),
        selected: Bool,
        compact: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: 9)) : AnyLayout(VStackLayout(spacing: 10))
        return Button(action: action) {
            layout {
                Image(systemName: option.icon)
                    .font(.system(size: compact ? 13 : 19, weight: .semibold))
                    .foregroundStyle(selected ? .white : WTheme.accent)
                    .frame(width: compact ? 30 : 42, height: compact ? 30 : 42)
                    .background(
                        selected ? AnyShapeStyle(WTheme.accent) : AnyShapeStyle(WTheme.accent.opacity(0.12)),
                        in: Circle()
                    )
                Text(option.label)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, compact ? 11 : 0)
            .frame(maxWidth: .infinity, alignment: compact ? .leading : .center)
            .frame(height: compact ? 52 : 104)
            .background(
                selected ? AnyShapeStyle(WTheme.accent.opacity(0.08)) : AnyShapeStyle(Color(.secondarySystemBackground)),
                in: RoundedRectangle(cornerRadius: 17)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 17)
                    .strokeBorder(selected ? WTheme.accent : .clear, lineWidth: 1.8)
            )
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: compact ? 15 : 19))
                        .foregroundStyle(.white, WTheme.accent)
                        .padding(compact ? 4 : 7)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                }
            }
        }
        .buttonStyle(PressableButtonStyle())
        .sensoryFeedback(.selection, trigger: selected)
    }

    private func sizeChip(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(selected ? .white : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(
                    selected ? AnyShapeStyle(WTheme.accent) : AnyShapeStyle(Color(.secondarySystemBackground)),
                    in: Capsule()
                )
        }
        .buttonStyle(PressableButtonStyle())
        .sensoryFeedback(.selection, trigger: selected)
    }

    // MARK: - Flow

    private var canAdvance: Bool {
        switch page {
        case .name:
            return !firstName.trimmingCharacters(in: .whitespaces).isEmpty
                && !lastName.trimmingCharacters(in: .whitespaces).isEmpty
                && (ownedWorkspace == nil || !workspaceName.trimmingCharacters(in: .whitespaces).isEmpty)
        case .referral:
            return referralSource != nil
        case .role, .teamSize:
            return true
        }
    }

    private func goBack() {
        guard let previous = Page(rawValue: page.rawValue - 1) else { return }
        errorMessage = nil
        direction = -1
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
            page = previous
        }
    }

    private func advance(skipping: Bool = false) async {
        guard canAdvance || skipping else { return }
        errorMessage = nil
        if page == .teamSize {
            await submit()
            return
        }
        focusedName = nil
        direction = 1
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
            page = Page(rawValue: page.rawValue + 1) ?? .teamSize
        }
    }

    private func submit() async {
        busy = true
        do {
            try await env.session.completeOnboarding(
                firstName: firstName.trimmingCharacters(in: .whitespaces),
                lastName: lastName.trimmingCharacters(in: .whitespaces),
                referralSource: referralSource ?? "other",
                role: role,
                teamSize: teamSize,
                workspaceName: ownedWorkspace == nil ? nil : workspaceName.trimmingCharacters(in: .whitespaces)
            )
            // The view unmounts as the session phase flips, so fire the
            // arrival haptic directly instead of via sensoryFeedback.
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            withAnimation(.easeOut(duration: 0.2)) {
                errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
            }
            errorPulse += 1
        }
        busy = false
    }

    /// The workspace made at sign-up; someone who joined by invitation does not name theirs.
    private var ownedWorkspace: Organization? {
        let all = env.session.memberships
        guard all.count == 1, let only = all.first, only.role == "owner" else { return nil }
        return only.organization
    }

    private func prefillName() {
        if let name = ownedWorkspace?.name {
            // The name made up at sign-up is not offered back; a company address suggests a better one.
            workspaceName = WorkspaceNaming.isDefault(name) ? WorkspaceNaming.suggestion(from: env.session.user?.email ?? "") : name
        }
        firstName = env.session.user?.firstName ?? ""
        lastName = env.session.user?.lastName ?? ""
        // CreateUser defaults the first name to the email local part;
        // don't present that as if the user typed it.
        if let email = env.session.user?.email, email.hasPrefix(firstName + "@") {
            firstName = ""
        }
    }
}

/// Mirrors web `workspaceName.ts`.
enum WorkspaceNaming {
    private static let personal: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "hotmail.co.uk", "hotmail.fr", "live.com", "msn.com",
        "yahoo.com", "yahoo.co.uk", "yahoo.fr", "ymail.com", "rocketmail.com", "aol.com", "icloud.com", "me.com", "mac.com",
        "proton.me", "protonmail.com", "pm.me", "gmx.com", "gmx.de", "gmx.net", "web.de", "yandex.com", "yandex.ru",
        "mail.ru", "zohomail.com", "qq.com", "163.com", "126.com", "naver.com", "hey.com", "fastmail.com", "tutanota.com",
    ]

    static func isDefault(_ name: String) -> Bool { name == "My Organization" || name.hasSuffix("'s Organization") }

    /// "mia@north-star.io" gives "North Star"; a free mail address gives "".
    static func suggestion(from email: String) -> String {
        guard let domain = email.split(separator: "@").last?.lowercased(), email.contains("@"), domain.contains("."),
              !personal.contains(domain) else { return "" }
        let labels = domain.split(separator: ".").map(String.init)
        guard labels.count > 1 else { return "" }
        // Skips the "co" of "acme.co.uk".
        let at = labels.count > 2 && labels[labels.count - 2].count <= 3 ? labels.count - 3 : labels.count - 2
        return labels[at].split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

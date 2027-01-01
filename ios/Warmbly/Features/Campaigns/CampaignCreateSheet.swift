import SwiftUI
import UIKit

/// Campaign creation as a stepped onboarding flow wearing the same air as
/// sign-in: the sky with its flight ambience and a step badge up top, a
/// full-bleed white sheet with the questions below. A quick draft asks for the
/// name, pace and folder; the guided setup continues into leads, emails,
/// schedule and senders (CampaignGuidedSetup). Both save one draft through
/// CampaignCreateSubmitter and never send, test or start. On success the new
/// campaign is handed back so the caller can push its detail.
struct CampaignCreateFlow: View {
    private enum Page: Int, CaseIterable {
        case name, pace, folder

        var icon: String {
            switch self {
            case .name: "pencil.line"
            case .pace: "speedometer"
            case .folder: "folder.fill"
            }
        }

        var skyLabel: String {
            switch self {
            case .name: "Name your campaign"
            case .pace: "Sending pace"
            case .folder: "Keep it organized"
            }
        }
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let store: CampaignsStore
    let onCreated: (Campaign) -> Void

    @State private var page = Page.name
    @State private var direction = 1.0
    @State private var draft = CampaignCreateDraft()
    /// The guided setup instead of the quick draft.
    @State private var guided = false
    @State private var showGuided = false
    @State private var submitter = CampaignCreateSubmitter()
    @State private var confirmDiscard = false
    /// A save is asked while an earlier one may have gone through and can't simply be resent.
    @State private var confirmResend = false
    /// The member and workspace the answers were entered in.
    @State private var draftOwner: WorkspaceOwner?
    @State private var errorMessage: String?
    @State private var errorPulse = 0
    @State private var badgeAppeared = false
    /// The 40fps flight-scene canvas mounts only after the cover's slide-up
    /// finishes, so presenting the flow never competes with it for frames.
    @State private var ambienceReady = false

    @State private var folderQuery = ""

    @FocusState private var focusedField: Field?
    private enum Field { case name, description, folderSearch }

    /// Per-mailbox daily budgets, mirroring the product's conservative
    /// defaults (50 is the built-in cap; fresh mailboxes should start low).
    private static let paceOptions: [(value: Int, label: String, detail: String, icon: String)] = [
        (10, "Gentle", "Fresh mailboxes", "leaf.fill"),
        (25, "Steady", "Warming up", "thermometer.sun.fill"),
        (50, "Standard", "Proven mailboxes", "gauge.with.dots.needle.50percent"),
    ]

    /// The member's campaign folders (session), in position order.
    private var folders: [UserGroup] {
        (env.session.user?.folders ?? []).sorted { ($0.position ?? 0) < ($1.position ?? 0) }
    }

    /// The folder page only exists when there are folders to file into.
    private var pages: [Page] {
        folders.isEmpty ? [.name, .pace] : [.name, .pace, .folder]
    }

    private var stepIndex: Int { pages.firstIndex(of: page) ?? 0 }
    private var isLastPage: Bool { page == pages.last }
    private var busy: Bool { submitter.busy }
    private var access: CampaignAccess { CampaignAccess(session: env.session) }

    private var trimmedName: String { draft.trimmedName }

    private var stepText: String {
        guided ? "Then leads, emails, schedule and senders" : "Step \(stepIndex + 1) of \(pages.count)"
    }

    private var shownError: String? {
        submitter.issue ?? submitter.savedNote ?? submitter.linkIssue ?? errorMessage
            ?? (access.create || submitter.saved != nil ? nil : "Your access doesn't allow creating campaigns in this workspace.")
    }

    /// The answers can't change while a save is out or after one landed.
    private var locked: Bool { busy || submitter.saved != nil }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                SkyBackdrop()
                VStack(spacing: 0) {
                    topBar
                    skyArea
                    sheet
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $showGuided) {
                CampaignGuidedSetup(draft: $draft, submitter: submitter, folders: folders,
                                    save: { requestSave() }, openSaved: { openSaved() })
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Close") { requestClose() }.disabled(busy)
                        }
                    }
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: page)
        .sensoryFeedback(.error, trigger: errorPulse)
        .interactiveDismissDisabled(busy || submitter.uncertain || (submitter.saved == nil && draft.dirty))
        .confirmationDialog(submitter.uncertain ? "Close without an answer?" : "Discard this campaign?",
                            isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button(submitter.uncertain ? "Close" : "Discard", role: .destructive) { close() }
            Button("Keep editing", role: .cancel) {}
        } message: {
            Text(submitter.uncertain
                 ? "Your last save didn't get a clear answer, so the campaign may be in Drafts. Closing drops what you entered here."
                 : "Nothing has been saved yet, so what you entered is lost.")
        }
        .confirmationDialog("Your last save may have gone through", isPresented: $confirmResend, titleVisibility: .visible) {
            if submitter.canResend(env.session) {
                Button("Resend the earlier request") { run(.resend) }
                Button("Save these answers as a new campaign", role: .destructive) { run(.startOver) }
            } else {
                Button("I checked Drafts, save as new", role: .destructive) { run(.startOver) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(submitter.canResend(env.session)
                 ? "It got no answer. Resending asks for that answer and keeps the earlier answers and lists, not your changes. Saving these as new could leave two campaigns if the first one saved. Check Drafts if unsure."
                 : "Warmbly can't tell whether it saved, and it can't be resent safely. Check Drafts first: saving these answers as new could leave two campaigns. Your edits are kept either way.")
        }
        .onChange(of: env.session.workspaceOwner) { _, owner in workspaceMoved(to: owner) }
        .task {
            if draftOwner == nil { draftOwner = env.session.workspaceOwner }
            try? await Task.sleep(for: .milliseconds(480))
            withAnimation(.easeIn(duration: 0.7)) { ambienceReady = true }
            if page == .name, draft.name.isEmpty { focusedField = .name }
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
        HStack(spacing: 12) {
            if page != .name {
                Button {
                    goBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(.white.opacity(0.16), in: Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("Back")
                .transition(.opacity.combined(with: .scale(scale: 0.7)))
            }

            HStack(spacing: 8) {
                WarmblyLogo()
                    .fill(.white)
                    .frame(width: 27, height: 28)
                Text("New campaign")
                    .font(.system(size: 20, weight: .heavy))
                    .tracking(-0.4)
                    .foregroundStyle(.white)
                    .fixedSize()
            }
            .shadow(color: Color(hex: 0x0C4A6E).opacity(0.25), radius: 8, y: 3)

            Spacer()

            Button {
                requestClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 34, height: 34)
                    .background(.white.opacity(0.16), in: Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(busy)
            .accessibilityLabel("Cancel")
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .animation(.spring(response: 0.45, dampingFraction: 0.86), value: page)
    }

    /// The animated sky window: flight ambience plus the current page's badge.
    /// Picks the tallest badge that fits so the keyboard on the name page
    /// only compacts it, never kills it.
    private var skyArea: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { focusedField = nil }

            if ambienceReady {
                HeroFlightScene()
                    .transition(.opacity)
            }

            pageBadge
                .scaleEffect(badgeAppeared ? 1 : 0.9)
                .opacity(badgeAppeared ? 1 : 0)
        }
        .frame(maxWidth: .infinity, minHeight: 40, maxHeight: .infinity)
        .animation(.spring(response: 0.5, dampingFraction: 0.85), value: page)
        .onAppear {
            withAnimation(.spring(response: 0.7, dampingFraction: 0.75).delay(0.05)) {
                badgeAppeared = true
            }
        }
    }

    private var pageBadge: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 12) {
                ZStack {
                    Circle().fill(.white.opacity(0.16))
                    Circle().strokeBorder(.white.opacity(0.3), lineWidth: 1)
                    Image(systemName: page.icon)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                }
                .frame(width: 54, height: 54)

                VStack(spacing: 4) {
                    Text(page.skyLabel)
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(.white)
                        .contentTransition(.opacity)
                    Text(stepText)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                        .contentTransition(.numericText())
                }

                pageSegments
            }
            .padding(.vertical, 16)

            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(.white.opacity(0.16))
                    Circle().strokeBorder(.white.opacity(0.3), lineWidth: 1)
                    Image(systemName: page.icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 4) {
                    Text(page.skyLabel)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.opacity)
                    HStack(spacing: 7) {
                        pageSegments
                        Text(stepText)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.7))
                            .contentTransition(.numericText())
                    }
                }
            }
            .padding(.vertical, 8)
        }
        .shadow(color: Color(hex: 0x0C4A6E).opacity(0.25), radius: 6, y: 2)
    }

    private var pageSegments: some View {
        HStack(spacing: 6) {
            ForEach(Array(pages.enumerated()), id: \.offset) { index, segment in
                Capsule()
                    .fill(.white.opacity(index <= stepIndex ? 0.95 : 0.3))
                    .frame(width: segment == page ? 26 : 14, height: 4)
            }
        }
    }

    // MARK: - The sheet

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
                .fill(Color(.systemBackground)
                    .shadow(.drop(color: Color(hex: 0x0F172A).opacity(0.28), radius: 34, y: -6)))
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
            case .pace: pacePage
            case .folder: folderPage
            }
        }
        .disabled(locked)
        .padding(.top, 30)
        .padding(.bottom, 8)
        .transition(pageTransition)
    }

    private var footer: some View {
        VStack(spacing: 12) {
            if let shownError {
                Text(shownError)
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
                        ProgressView().tint(.white)
                    } else {
                        HStack(spacing: 8) {
                            Text(primaryLabel)
                            if isLastPage, !guided, submitter.saved == nil {
                                Image(systemName: "paperplane.fill")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                        }
                    }
                }
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .background(
                    LinearGradient(
                        colors: !canAdvance && !busy
                            ? [WTheme.accent.opacity(0.35), WTheme.accent.opacity(0.35)]
                            : [Color(hex: 0x0EA5E9), Color(hex: 0x0284C7)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    in: RoundedRectangle(cornerRadius: 17)
                )
                .shadow(color: !canAdvance ? .clear : Color(hex: 0x0284C7).opacity(0.32), radius: 12, y: 6)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(busy || !canAdvance)
            .animation(.easeOut(duration: 0.18), value: canAdvance)

            if page == .folder, submitter.saved == nil {
                Button("No folder") {
                    draft.folderID = nil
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
        .animation(.easeOut(duration: 0.2), value: shownError != nil)
    }

    // MARK: - Pages

    private func pageTitle(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 30, weight: .bold))
                .tracking(-0.6)
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.system(size: 15.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 22)
    }

    private var namePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle("Name your campaign", guided
                      ? "Optional. Left blank, it's saved as “\(CampaignCreateDraft.generatedName())”."
                      : "Next, add steps, senders and leads from your campaign.")

            VStack(spacing: 12) {
                textInput(guided ? CampaignCreateDraft.generatedName() : "Campaign name", text: $draft.name, field: .name, submitLabel: .next) {
                    focusedField = .description
                }
                .overlay(alignment: .trailing) {
                    if !trimmedName.isEmpty {
                        // The server counts bytes, so an accented name reaches the limit sooner.
                        Text("\(trimmedName.utf8.count)/50")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(trimmedName.utf8.count > 50 ? AnyShapeStyle(WTheme.negative) : AnyShapeStyle(.tertiary))
                            .contentTransition(.numericText())
                            .padding(.trailing, 16)
                    }
                }
                textInput("Description (optional)", text: $draft.description, field: .description, submitLabel: .continue) {
                    Task { await advance() }
                }
                if let issue = draft.nameIssue(required: false) {
                    Text(issue)
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.negative)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.bottom, 18)

            VStack(spacing: 10) {
                modeTile(
                    "Quick draft", detail: "Name, pace and folder. Add the rest on the campaign.",
                    icon: "bolt.fill", selected: !guided
                ) { guided = false }
                modeTile(
                    "Plan it all now", detail: "Leads, emails, schedule and senders, with an estimate.",
                    icon: "list.bullet.rectangle.portrait.fill", selected: guided
                ) { guided = true }
            }
        }
    }

    private func modeTile(_ title: String, detail: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                action()
                if page == .name { errorMessage = nil }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(selected ? .white : WTheme.accent)
                    .frame(width: 34, height: 34)
                    .background(selected ? AnyShapeStyle(WTheme.accent) : AnyShapeStyle(WTheme.accent.opacity(0.12)), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(selected ? AnyShapeStyle(WTheme.accent) : AnyShapeStyle(.tertiary))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? AnyShapeStyle(WTheme.accent.opacity(0.08)) : AnyShapeStyle(Color(.secondarySystemBackground)),
                in: RoundedRectangle(cornerRadius: 17)
            )
            .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(selected ? WTheme.accent : .clear, lineWidth: 1.8))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(locked)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .sensoryFeedback(.selection, trigger: selected)
    }

    private func textInput(
        _ placeholder: String,
        text: Binding<String>,
        field: Field,
        submitLabel: SubmitLabel,
        onSubmit: @escaping () -> Void
    ) -> some View {
        TextField(placeholder, text: text)
            .focused($focusedField, equals: field)
            .submitLabel(submitLabel)
            .onSubmit(onSubmit)
            .font(.system(size: 16.5))
            .padding(.horizontal, 16)
            .padding(.trailing, field == .name ? 44 : 0)
            .frame(height: 56)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 17))
            .overlay(
                RoundedRectangle(cornerRadius: 17)
                    .strokeBorder(focusedField == field ? WTheme.accent : .clear, lineWidth: 1.8)
            )
            .animation(.easeOut(duration: 0.18), value: focusedField)
    }

    private var pacePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle("How fast should it send?", "Per mailbox, per day, spread out through the day. You can change this anytime.")

            HStack(spacing: 12) {
                ForEach(Self.paceOptions, id: \.value) { option in
                    paceTile(option, selected: draft.dailyLimit == option.value) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                            draft.dailyLimit = option.value
                        }
                    }
                }
            }
            .padding(.bottom, 10)

            // An exact ceiling for anything the three presets do not cover.
            PreciseIntegerField(
                title: "Exact daily limit", state: .whole(draft.dailyLimit), range: CampaignEstimateRequest.dailyLimits,
                unit: "a day", note: "Per mailbox, per day. A ceiling, not a target.", disabled: busy
            ) { value in if let value { draft.dailyLimit = value } }
            .padding(.horizontal, 14)
            .frame(minHeight: 50)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 17))
            .padding(.bottom, 10)

            CampaignPaceEstimate(dailyLimit: draft.dailyLimit)
                .padding(.bottom, 14)

            VStack(spacing: 10) {
                ruleRow(
                    "Stop on reply",
                    detail: "Pause the sequence when they answer.",
                    icon: "arrowshape.turn.up.left.fill",
                    isOn: $draft.stopOnReply
                )
                ruleRow(
                    "Open tracking",
                    detail: "Know when your emails get opened.",
                    icon: "envelope.open.fill",
                    isOn: $draft.openTracking
                )
                ruleRow(
                    "Link tracking",
                    detail: "Know when links get clicked.",
                    icon: "link",
                    isOn: $draft.linkTracking
                )
            }
        }
    }

    private func paceTile(
        _ option: (value: Int, label: String, detail: String, icon: String),
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: option.icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(selected ? .white : WTheme.accent)
                    .frame(width: 38, height: 38)
                    .background(
                        selected ? AnyShapeStyle(WTheme.accent) : AnyShapeStyle(WTheme.accent.opacity(0.12)),
                        in: Circle()
                    )
                Text("\(option.value)/day")
                    .font(.system(size: 15, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                Text(option.detail)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 118)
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
                        .font(.system(size: 17))
                        .foregroundStyle(.white, WTheme.accent)
                        .padding(6)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                }
            }
        }
        .buttonStyle(PressableButtonStyle())
        .sensoryFeedback(.selection, trigger: selected)
    }

    private func ruleRow(_ title: String, detail: String, icon: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WTheme.accent)
                .frame(width: 34, height: 34)
                .background(WTheme.accent.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14.5, weight: .semibold))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(WTheme.accent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 17))
    }

    /// Folders shown on the folder page, filtered by the search box once the
    /// list is big enough to need one.
    private var visibleFolders: [UserGroup] {
        let trimmed = folderQuery.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return folders }
        return folders.filter { ($0.name ?? "").localizedCaseInsensitiveContains(trimmed) }
    }

    private var folderPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle("File it in a folder?", "Optional. Folders keep the campaign list browsable as it grows.")

            if folders.count > 8 {
                folderSearchField
                    .padding(.bottom, 12)
            }

            // Two-up chips so big folder libraries stay a short scroll, not
            // a wall of full-width rows.
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(visibleFolders) { folder in
                    folderChip(folder, selected: draft.folderID == folder.id) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                            draft.folderID = draft.folderID == folder.id ? nil : folder.id
                        }
                    }
                }
            }

            if visibleFolders.isEmpty {
                Text("No folders match \"\(folderQuery.trimmingCharacters(in: .whitespaces))\"")
                    .font(.system(size: 13.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            }
        }
    }

    private var folderSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("Search folders", text: $folderQuery)
                .focused($focusedField, equals: .folderSearch)
                .font(.system(size: 15))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !folderQuery.isEmpty {
                Button {
                    folderQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear folder search")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(focusedField == .folderSearch ? WTheme.accent : .clear, lineWidth: 1.8)
        )
        .animation(.easeOut(duration: 0.18), value: focusedField)
    }

    private func folderChip(_ folder: UserGroup, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Circle()
                    .fill(Color(uniboxHex: folder.color) ?? WTheme.accent)
                    .frame(width: 10, height: 10)
                Text(folder.name ?? "Folder")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.white, WTheme.accent)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 13)
            .frame(height: 46)
            .background(
                selected ? AnyShapeStyle(WTheme.accent.opacity(0.08)) : AnyShapeStyle(Color(.secondarySystemBackground)),
                in: RoundedRectangle(cornerRadius: 14)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(selected ? WTheme.accent : .clear, lineWidth: 1.8)
            )
        }
        .buttonStyle(PressableButtonStyle())
        .sensoryFeedback(.selection, trigger: selected)
    }

    // MARK: - Flow

    private var primaryLabel: String {
        if submitter.saved != nil { return guided ? "Continue setup" : "Open campaign" }
        if guided { return "Continue setup" }
        if !isLastPage { return "Continue" }
        return submitter.canResend(env.session) ? "Try again" : "Create campaign"
    }

    private var canAdvance: Bool {
        if submitter.saved != nil { return true }
        guard access.create else { return false }
        switch page {
        case .name:
            return draft.nameIssue(required: !guided) == nil
        case .pace:
            return CampaignEstimateRequest.dailyLimits.contains(draft.dailyLimit)
        case .folder:
            return true
        }
    }

    /// Closing asks first while anything entered would be lost or a save has no answer; a saved draft is already in Drafts.
    private func requestClose() {
        guard !busy else { return }
        if submitter.saved == nil, submitter.uncertain || draft.dirty {
            confirmDiscard = true
        } else {
            close()
        }
    }

    private func close() {
        guard !busy else { return }
        submitter.reset()
        dismiss()
    }

    /// Lists, tags and folders belong to the workspace they were picked in; nothing entered carries to another member.
    private func workspaceMoved(to owner: WorkspaceOwner?) {
        guard let owner else { return }
        guard let before = draftOwner else {
            draftOwner = owner
            return
        }
        guard owner != before else { return }
        draftOwner = owner
        if owner.userID != before.userID {
            submitter.reset()
            draft = CampaignCreateDraft()
            dismiss()
            return
        }
        guard submitter.saved == nil else { return }
        if !draft.segmentIDs.isEmpty || !draft.tagIDs.isEmpty || draft.folderID != nil {
            // Every active mailbox would send in place of the tagged ones, so that needs choosing again.
            if !draft.tagIDs.isEmpty { draft.sendersCleared = true }
            draft.segmentIDs = []
            draft.tagIDs = []
            draft.folderID = nil
            errorMessage = "The workspace changed, so the lists, sender tags and folder were cleared."
        }
    }

    private func goBack() {
        guard stepIndex > 0 else { return }
        errorMessage = nil
        submitter.dismissIssue()
        direction = -1
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
            page = pages[stepIndex - 1]
        }
    }

    private func advance(skipping: Bool = false) async {
        guard canAdvance || skipping else { return }
        errorMessage = nil
        if guided {
            focusedField = nil
            showGuided = true
            return
        }
        if submitter.saved != nil {
            openSaved()
            return
        }
        if isLastPage || skipping {
            requestSave()
            return
        }
        focusedField = nil
        direction = 1
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
            page = pages[stepIndex + 1]
        }
    }

    /// The body this mode saves: today's quick fields, or the whole guided draft.
    private var saveBody: WorkspaceDocument { guided ? draft.guidedBody() : draft.quickBody() }
    private var saveSegments: [String] { guided ? draft.segmentIDs : [] }

    /// An unanswered save is resent unchanged; anything else after it asks first.
    private func requestSave() {
        guard !busy, submitter.saved == nil else { return }
        if !submitter.uncertain {
            run(.new)
        } else if submitter.canResend(env.session), !submitter.pendingDiffers(from: saveBody, segments: saveSegments) {
            run(.resend)
        } else {
            confirmResend = true
        }
    }

    private func run(_ intent: CampaignCreateSubmitter.Intent) {
        guard !busy else { return }
        let body = saveBody
        let segments = saveSegments
        Task {
            switch await submitter.submit(body, segments: segments, intent: intent, env: env, store: store) {
            case let .open(campaign): finish(campaign)
            case .saved, .stopped: errorPulse += 1
            case .ignored: break
            }
        }
    }

    /// Opens the saved draft only where it was saved; otherwise says where it is and keeps the flow open.
    private func openSaved() {
        Task {
            if let campaign = await submitter.openable(env) { finish(campaign) } else { errorPulse += 1 }
        }
    }

    private func finish(_ campaign: Campaign) {
        // The cover dismisses at once, so the haptic fires directly rather than through sensoryFeedback.
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismiss()
        onCreated(campaign)
    }
}

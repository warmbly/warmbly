import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Full-screen add-a-mailbox flow covering every source the dashboard offers; dismissal always goes through `onClose()`.
struct MailboxConnectFlow: View {
    var onClose: () -> Void = {}
    var onConnected: ((EmailAccount) -> Void)? = nil
    /// A background import started; its mailboxes arrive as it runs.
    var onImported: (() -> Void)? = nil

    private enum Page: Hashable {
        case provider, google, microsoft
        case twoStep, createPassword, appConnect
        case account, imap, smtp
        case grants, users
        case vendors, vendorKey, vendorMailboxes
        case fileSource, fileReview
        case running, done
    }

    private enum Route { case undecided, oauth, appPassword, grant, other, vendor, file, cloud }

    private enum WarmupOffer: Equatable {
        case offer, starting, active, failed(String)
    }

    private enum Field: Hashable {
        case name, email, appPassword, search, sharedPassword, paste
        case imapHost, imapPort, imapUser, imapPass
        case smtpHost, smtpPort, smtpUser, smtpPass
        case vendorLabel, vendorField(String)
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.openURL) private var openURL
    @Namespace private var hero

    @State private var page = Page.provider
    @State private var route = Route.undecided
    @State private var chosen: String?
    @State private var direction = 1.0
    @State private var scroll = ScrollPosition(edge: .top)

    // What this instance offers.
    @State private var sourcesLoaded = false
    @State private var grantConfig: MailboxGrantConfig?
    @State private var grants: [MailboxGrant]?
    @State private var catalog: [VendorCatalogEntry]?
    @State private var vendorConnections: [VendorConnection] = []
    @State private var cloudMailboxes: [CloudWorkspaceMailbox] = []
    /// The newest source read; an older one's answer is dropped.
    @State private var sourcesTicket = 0
    /// What the lists on screen were read for.
    @State private var sourcesScope: SourceScope?
    @State private var pickingCloud = false
    /// Mailboxes the Cloud picker connected while it was open, handed on when it closes.
    @State private var cloudConnected: [EmailAccount] = []
    @State private var checkingGrant: String?

    // Picking mailboxes from a grant or a vendor account.
    @State private var grantProvider = GrantProvider.google
    @State private var grant: MailboxGrant?
    @State private var users: [GrantDirectoryUser]?
    @State private var vendorEntry: VendorCatalogEntry?
    @State private var vendorConnection: VendorConnection?
    @State private var vendorViaKey = false
    @State private var vendorMailboxes: [VendorMailbox]?
    @State private var listError: String?
    @State private var picked: Set<String> = []
    @State private var query = ""
    /// A grant import's own warmup choices, kept apart from the vendor and file imports' draft.
    @State private var grantDefaults = MailboxImportDefaults()
    @State private var confirmingGrantConnect = false
    /// The grant connect the member confirmed; a reauth or an unchanged retry sends exactly this.
    @State private var grantConnect: GrantConnectIntent?
    @State private var showReauth = false

    // Per-mailbox provider sign-in.
    @State private var oauthProvider = MailboxOAuthProvider.gmail
    @State private var signingIn: MailboxOAuthProvider?
    /// Providers this server refused a sign-in for; their rows say why instead.
    @State private var oauthRefused: [MailboxOAuthProvider: String] = [:]
    @State private var settingUpGrant = false

    // Linking a vendor workspace (GraphKit)
    @State private var confirmingLink: VendorCatalogEntry?
    @State private var linkAutoAdd = true
    /// The account the open confirmation relinks; nil links a new independent account.
    @State private var linkRelinking: VendorConnection?
    @State private var linking = false
    /// An approval whose sheet closed with no trusted return, waiting for the member to say they approved.
    @State private var unconfirmedLink: UnconfirmedLink?
    @State private var vendorExisting = "update"
    @State private var confirmingVendorImport = false
    /// The vendor import the member confirmed, kept while its outcome is unknown so an unchanged retry settles it.
    @State private var vendorImport: MailboxImportIntent?

    // Vendor key form
    @State private var vendorLabel = ""
    @State private var vendorValues: [String: String] = [:]

    // File import
    @State private var fileFromGoogle = false
    @State private var pickingFile = false
    /// The file or list, its columns, choices and shared password; dropped on a member, workspace or role change.
    @State private var fileDraft = MailboxFileImportDraft()
    @State private var editingColumns = false
    @State private var confirmingFileImport = false
    @State private var confirmingUnknownRetry = false
    @State private var showImports = false
    @State private var showAllDomains = false
    /// Polling an import's progress stopped on an error; the running page offers to check again.
    @State private var pollProblem: String?
    @State private var pollAttempt = 0
    // Warmup for a file import, starting from what this member remembered here.
    @State private var importDefaults = MailboxImportDefaults()
    /// Tracking and redirect choices for the reviewed list's domains, and the inputs they were made for.
    @State private var fileDomains = ImportDomainChoiceModel()
    @State private var fileDomainsKey: MailboxFileImportDraft.Key?
    /// Tracking and redirect choices for the picked grant or vendor mailboxes' domains.
    @State private var sourceDomains = ImportDomainChoiceModel()
    /// Domain choices an accepted import carried, for what is left to do afterwards.
    @State private var sentDomains: SentDomains?
    @State private var showSendingDomains = false

    // The background job a grant, vendor or file import starts.
    @State private var job: MailboxImportJob?
    /// Who started `job`, where and under which sign-in; it is followed and shown only while all of them hold.
    @State private var jobScope: MailboxFileImportDraft.Scope?
    /// Domain choices of the grant connect waiting for its answer.
    @State private var pendingSentDomains: SentDomains?

    private struct SentDomains: Equatable {
        var choices: MailboxImportDomainChoices
        var dnsLeft: Int
    }

    /// A grant connect or vendor import as the screen would send it now: target, exact bytes and what it covers.
    private struct SourceRequest: Equatable {
        var route: Route
        var sourceID: String
        var path: String
        var body: Data
        var count: Int
        var warmup: MailboxImportWarmup
        var sent: SentDomains
    }

    /// What a confirmation showed, and who, where and under which sign-in it was shown; only this is ever sent from it.
    private struct SourceReview: Equatable {
        var request: SourceRequest
        var owner: WorkspaceOwner
        var origin: String
        var identity: Int
        var summary: String
    }

    /// The file import a confirmation showed: the preview's inputs and the exact form fields they make.
    private struct FileReview: Equatable {
        var key: MailboxFileImportDraft.Key
        var fields: [String: String]
        var choices: MailboxImportDomainChoices
        var dnsLeft: Int
        var owner: WorkspaceOwner
        var origin: String
        var identity: Int
        var summary: String
    }

    /// The reviewed grant or vendor import its dialog shows and sends.
    @State private var sourceReview: SourceReview?
    /// The reviewed file import its dialog shows and sends.
    @State private var fileReview: FileReview?

    // One mailbox
    @State private var name = ""
    @State private var email = ""
    @State private var appPassword = ""
    @State private var imapHost = ""
    @State private var imapPort = "993"
    @State private var imapUsername = ""
    @State private var imapPassword = ""
    @State private var smtpHost = ""
    @State private var smtpPort = "587"
    @State private var sameLogin = true
    @State private var smtpUsername = ""
    @State private var smtpPassword = ""
    @State private var filledFor: String?

    @State private var busy = false
    @State private var errorMessage: String?
    @State private var errorPulse = 0
    @State private var connectedAccount: EmailAccount?
    @State private var warmupOffer = WarmupOffer.offer

    @FocusState private var focused: Field?

    private static let push = Animation.spring(response: 0.5, dampingFraction: 0.86)

    var body: some View {
        withReviewDialogs
    }

    private var backdrop: some View {
        ZStack(alignment: .top) {
            WTheme.canvas
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { focused = nil }
            sheet
        }
    }

    private var withLoadEffects: some View {
        backdrop
            .task {
                #if DEBUG
                if applyDebugLaunch() { return }
                #endif
                await loadSources()
            }
            .task(id: "\(job?.id ?? "")#\(pollAttempt)") { await pollJob() }
            .task(id: fileOwnerKey) { _ = await bindFileDraft() }
            // A confirmation shown for one member or workspace never sends for another.
            .onChange(of: currentOwner) { _, _ in
                confirmingGrantConnect = false
                confirmingVendorImport = false
                confirmingFileImport = false
                confirmingUnknownRetry = false
                sourceReview = nil
                fileReview = nil
                if let jobScope, jobScope.owner != currentOwner { dropForeignJob() }
            }
            .onChange(of: sourceScopeKey) { _, _ in
                // Only a different member, workspace or server, or lost access, leaves the page; any change re-reads the lists.
                let held = sourcesScope
                sourceScopeChanged(leave: held?.userID != env.session.user?.id || held?.orgID != env.session.currentOrgID
                    || held?.origin != APIClient.originKey() || !env.session.canAct(.manageEmails))
            }
            .onDisappear { fileDraft.discard() }
    }

    private var withImportSheets: some View {
        withLoadEffects
            .sheet(isPresented: $editingColumns) {
                MailboxImportColumnsSheet(draft: fileDraft) { fileDraft.applyMapping($0) }
            }
            .sheet(isPresented: $showSendingDomains) {
                NavigationStack {
                    SendingDomainsView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Close") { showSendingDomains = false } }
                        }
                }
            }
            .sheet(isPresented: $showImports) {
                NavigationStack {
                    MailboxImportsView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Close") { showImports = false } }
                        }
                }
            }
            .confirmationDialog("\(fileImportLabel)?", isPresented: $confirmingFileImport, titleVisibility: .visible, presenting: fileReview) { review in
                Button(fileImportLabel) { Task { await startFileImport(review) } }
                Button("Cancel", role: .cancel) {}
            } message: { review in
                Text(review.summary)
            }
            .confirmationDialog("Start the import again?", isPresented: $confirmingUnknownRetry, titleVisibility: .visible) {
                Button("Open Imports") { showImports = true }
                Button("Start a second import", role: .destructive) {
                    fileDraft.acknowledgeUnknown()
                    // Only the import last reviewed, and only while the list on screen still makes exactly it.
                    if let review = fileReview {
                        Task { await startFileImport(review) }
                    } else {
                        Task { await reviewFileImport() }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The last start got no answer, so it may already be running. A second import connects nothing twice, but it updates every mailbox the first one connected.")
            }
    }

    private var withLinkSheets: some View {
        withImportSheets
            .sheet(isPresented: $showReauth) {
                ReauthSheet { Task { await sendGrantConnect() } }
            }
            .sheet(isPresented: $settingUpGrant) {
                NavigationStack {
                    MailboxGrantSetupView(provider: grantProvider, config: grantConfig) { created in
                        withAnimation(.snappy) {
                            grants = [created] + (grants ?? []).filter { $0.id != created.id }
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Close") { settingUpGrant = false } }
                    }
                }
            }
            .sheet(item: $confirmingLink) { entry in
                let relinking = linkRelinking
                GraphKitLinkConfirmSheet(vendor: entry.label, autoAdd: $linkAutoAdd, current: relinking?.autoAdd, relink: relinking != nil) {
                    confirmingLink = nil
                    // The choice, the account it was shown against and that account's setting travel with the approval from here on.
                    let chosen = linkAutoAdd
                    Task { await linkVendor(autoAdd: chosen, current: relinking?.autoAdd, relinking: relinking) }
                }
            }
            .alert("Did you approve Warmbly on GraphKit?", isPresented: Binding(get: { unconfirmedLink != nil }, set: { if !$0 { unconfirmedLink = nil } }),
                   presenting: unconfirmedLink) { pending in
                Button("I approved it") {
                    unconfirmedLink = nil
                    Task { await finishLink(pending.link, pending.approval) }
                }
                Button("Not yet", role: .cancel) { unconfirmedLink = nil }
            } message: { _ in
                Text("This server can't hand the answer back to the app. If GraphKit showed that the workspace is linked, Warmbly checks with GraphKit and adds it. Nothing is added otherwise.")
            }
    }

    private var withReviewDialogs: some View {
        withLinkSheets
            .confirmationDialog("Connect \(mailboxes(sourceReview?.request.count ?? 0))?", isPresented: $confirmingGrantConnect,
                                titleVisibility: .visible, presenting: sourceReview) { review in
                Button("Connect") { Task { await submitReviewed(review) } }
                Button("Cancel", role: .cancel) {}
            } message: { review in
                Text(review.summary)
            }
            .confirmationDialog("Import \(mailboxes(sourceReview?.request.count ?? 0))?", isPresented: $confirmingVendorImport,
                                titleVisibility: .visible, presenting: sourceReview) { review in
                Button("Import") { Task { await submitReviewed(review) } }
                Button("Cancel", role: .cancel) {}
            } message: { review in
                Text(review.summary)
            }
            .fileImporter(isPresented: $pickingFile, allowedContentTypes: Self.importTypes) { result in
                readFile(result)
            }
            .sensoryFeedback(.impact(weight: .light), trigger: page)
            .sensoryFeedback(.selection, trigger: chosen) { _, new in new != nil }
            .sensoryFeedback(.selection, trigger: picked)
            .sensoryFeedback(.error, trigger: errorPulse)
    }

    // MARK: - Paths

    private var pagePath: [Page] {
        switch route {
        case .undecided:
            if page == .google { return [.provider, .google] }
            if page == .microsoft { return [.provider, .microsoft] }
            return [.provider]
        case .oauth: return [.provider, oauthProvider == .gmail ? .google : .microsoft, .done]
        case .appPassword: return [.provider, .google, .twoStep, .createPassword, .appConnect, .done]
        case .grant: return [.provider, grantProvider == .google ? .google : .microsoft, .grants, .users, .running]
        case .other: return [.provider, .account, .imap, .smtp, .done]
        case .vendor: return [.provider, .vendors] + (vendorViaKey ? [.vendorKey] : []) + [.vendorMailboxes, .running]
        case .file: return (fileFromGoogle ? [.provider, .google] : [.provider]) + [.fileSource, .fileReview, .running]
        case .cloud: return [.provider, .done]
        }
    }

    private var stepIndex: Int { pagePath.firstIndex(of: page) ?? 0 }

    /// How far through the flow this step is; an estimate until a route is picked.
    private var progress: Double {
        if route == .undecided { return page == .provider ? 0.12 : 0.3 }
        return Double(stepIndex + 1) / Double(max(pagePath.count, 1))
    }

    private var finishedFlow: Bool { page == .done || (page == .running && job?.isRunning == false) }

    private var canGoBack: Bool { stepIndex > 0 && page != .done && page != .running }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            ZStack {
                if canGoBack {
                    Button(action: goBack) { chromeCircle("chevron.left") }
                        .buttonStyle(TapScaleStyle())
                        .accessibilityLabel("Back")
                        .disabled(busy)
                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
            }
            .frame(width: 40, height: 40)

            Spacer(minLength: 8)
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(WTheme.hairlineStrong)
                    Capsule()
                        .fill(finishedFlow ? WTheme.positive : WTheme.ink)
                        .frame(width: max(6, proxy.size.width * progress))
                }
            }
            .frame(width: 112, height: 5)
            .accessibilityElement()
            .accessibilityLabel("Step \(stepIndex + 1) of \(pagePath.count)")
            Spacer(minLength: 8)

            Button(action: onClose) { chromeCircle("xmark") }
                .buttonStyle(TapScaleStyle())
                .accessibilityLabel("Close")
                .disabled(busy)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .animation(.spring(response: 0.55, dampingFraction: 0.8), value: progress)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: canGoBack)
        .animation(.easeOut(duration: 0.3), value: finishedFlow)
    }

    private func chromeCircle(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(WTheme.ink)
            .frame(width: 40, height: 40)
            .background(WTheme.raised, in: Circle())
            .overlay(Circle().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
    }

    // Full width and running under both bars, so a step scrolls from any edge
    // and fades beneath the chrome instead of being cut at it.
    private var sheet: some View {
        // Always a ScrollView: ViewThatFits swaps identities when the
        // keyboard shrinks the space, which destroys the focused field.
        ScrollView {
            pageContent
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($scroll)
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .safeAreaBar(edge: .top) { topBar }
        .safeAreaBar(edge: .bottom) { footer.padding(.horizontal, 24) }
        .geometryGroup()
    }

    private var pageContent: some View {
        Group {
            switch page {
            case .provider: providerPage
            case .google: googlePage
            case .microsoft: microsoftPage
            case .twoStep: twoStepPage
            case .createPassword: createPasswordPage
            case .appConnect: appConnectPage
            case .account: accountPage
            case .imap: imapPage
            case .smtp: smtpPage
            case .grants: grantsPage
            case .users: usersPage
            case .vendors: vendorsPage
            case .vendorKey: vendorKeyPage
            case .vendorMailboxes: vendorMailboxesPage
            case .fileSource: fileSourcePage
            case .fileReview: fileReviewPage
            case .running: runningPage
            case .done: donePage
            }
        }
        .padding(.top, 22)
        .padding(.bottom, 12)
        .transition(.asymmetric(
            insertion: .move(edge: direction > 0 ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: direction > 0 ? .leading : .trailing)
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.96))
        ))
    }

    // MARK: - Header and marks

    /// The one header every step uses: its mark, a title and a line under it.
    private func header(_ mark: String, _ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            markView(mark, size: 56)
                .matchedGeometryEffect(id: mark, in: hero)
                .padding(.bottom, 18)
            Text(title)
                .displayFont(30)
                .foregroundStyle(WTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
            Text(subtitle)
                .font(.system(size: 15.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 24)
    }

    /// The tile that stands for a source, at any size. The same id in a row and
    /// in the next step's header is what makes it fly between them.
    @ViewBuilder
    private func markView(_ mark: String, size: CGFloat) -> some View {
        switch mark {
        case "home": IconTile(symbol: "tray.and.arrow.down.fill", tone: .sky, size: size)
        case "google": frameTile(size) { ProviderMark(mark: .google, size: size * 0.5) }
        case "microsoft": frameTile(size) { ProviderMark(mark: .microsoft, size: size * 0.5) }
        case "signin-gmail": frameTile(size) { ProviderMark(mark: .google, size: size * 0.5) }
        case "signin-outlook": frameTile(size) { ProviderMark(mark: .microsoft, size: size * 0.5) }
        case "other": frameTile(size) { logoGrid(["Host-zoho", "Host-yahoo", "Host-icloud", "Host-fastmail"], size: size) }
        case "vendor": frameTile(size) { logoGrid(["Vendor-inboxkit", "Vendor-zapmail", "Vendor-mailforge", "Vendor-scaledmail"], size: size) }
        case "grant": IconTile(symbol: "building.2.fill", tone: .sky, size: size)
        case "apppassword": IconTile(symbol: "key.fill", tone: .amber, size: size)
        case "file": IconTile(symbol: "tablecells.fill", tone: .emerald, size: size)
        case "done": IconTile(symbol: "checkmark", tone: .emerald, size: size)
        default:
            if mark.hasPrefix("vendor-") {
                let id = String(mark.dropFirst("vendor-".count))
                frameTile(size) {
                    ProviderMark(mark: MailboxBrand(provider: nil, mailHost: nil, vendor: id).mark, size: size * 0.56)
                }
            } else {
                IconTile(symbol: "envelope.fill", tone: .sky, size: size)
            }
        }
    }

    private func frameTile(_ size: CGFloat, @ViewBuilder content: () -> some View) -> some View {
        content()
            .frame(width: size, height: size)
            .background(.white, in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
            )
    }

    private func logoGrid(_ assets: [String], size: CGFloat) -> some View {
        let cell = size * 0.32
        let gap = size * 0.07
        return VStack(spacing: gap) {
            HStack(spacing: gap) {
                ProviderMark(mark: .asset(assets[0]), size: cell)
                ProviderMark(mark: .asset(assets[1]), size: cell)
            }
            HStack(spacing: gap) {
                ProviderMark(mark: .asset(assets[2]), size: cell)
                ProviderMark(mark: .asset(assets[3]), size: cell)
            }
        }
    }

    // MARK: - Choosing

    /// Marks the tapped option, lets the press read, then moves on.
    private func choose(_ id: String, then action: @escaping () -> Void) {
        guard chosen == nil, !busy else { return }
        errorMessage = nil
        withAnimation(.spring(response: 0.28, dampingFraction: 0.68)) { chosen = id }
        Task {
            try? await Task.sleep(for: .milliseconds(190))
            action()
            try? await Task.sleep(for: .milliseconds(650))
            chosen = nil
        }
    }

    /// Chevron at rest, a filled tick once the row is chosen.
    private func rowAccessory(_ on: Bool) -> some View {
        ZStack {
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WTheme.inkTertiary)
                .opacity(on ? 0 : 1)
                .scaleEffect(on ? 0.5 : 1)
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(WTheme.inkInverse)
                .frame(width: 22, height: 22)
                .background(WTheme.ink, in: Circle())
                .scaleEffect(on ? 1 : 0.3)
                .opacity(on ? 1 : 0)
        }
        .frame(width: 22)
        .animation(.spring(response: 0.28, dampingFraction: 0.62), value: on)
    }

    private func choiceRow(
        _ mark: String,
        title: String,
        sub: String,
        pill: String? = nil,
        index: Int,
        action: @escaping () -> Void
    ) -> some View {
        let on = chosen == mark
        return Button {
            choose(mark, then: action)
        } label: {
            HStack(spacing: 14) {
                markView(mark, size: 44)
                    .matchedGeometryEffect(id: mark, in: hero)
                    .scaleEffect(on ? 1.08 : 1)
                VStack(alignment: .leading, spacing: 3) {
                    if let pill {
                        Text(pill)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(WTheme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(WTheme.accentSoft, in: Capsule())
                            .padding(.bottom, 2)
                    }
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(WTheme.ink)
                    Text(sub)
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                rowAccessory(on)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(on ? WTheme.fill : WTheme.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(on ? WTheme.ink : WTheme.hairlineStrong, lineWidth: on ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(TapScaleStyle())
        .staggerIn(index)
    }

    /// A row for something this server cannot do, saying why instead of failing on tap.
    private func unavailableRow(_ mark: String, title: String, sub: String, index: Int) -> some View {
        HStack(spacing: 14) {
            markView(mark, size: 44).saturation(0).opacity(0.55)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(WTheme.inkSecondary)
                Text(sub)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
        .staggerIn(index)
    }

    private func numberedSteps(_ steps: [String]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, text in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(index + 1)")
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.ink)
                        .frame(width: 22, height: 22)
                        .background(WTheme.fill, in: Circle())
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                    Text(LocalizedStringKey(text))
                        .font(.system(size: 15))
                        .foregroundStyle(WTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .connectCard()
        .staggerIn(0)
    }

    private func linkButton(_ title: String, _ url: String) -> some View {
        Button {
            if let link = URL(string: url) { openURL(link) }
        } label: {
            HStack(spacing: 7) {
                Text(title)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12, weight: .semibold))
            }
        }
        .buttonStyle(OutlineButtonStyle(size: .regular))
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(WTheme.inkTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(WTheme.inkTertiary)
            .padding(.horizontal, 4)
    }

    private func loadingCard(_ text: String) -> some View {
        HStack(spacing: 12) {
            ProgressView()
            Text(text)
                .font(.system(size: 14.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .connectCard()
    }

    private func errorCard(_ text: String, retry: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(WTheme.negative)
                .fixedSize(horizontal: false, vertical: true)
            Button("Try again", action: retry)
                .buttonStyle(OutlineButtonStyle(size: .regular))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .connectCard()
    }

    private func hairlineDivider(inset: CGFloat) -> some View {
        Rectangle().fill(WTheme.hairline).frame(height: 1).padding(.leading, inset)
    }

    // MARK: - Footer

    private var showsPrimary: Bool {
        ![.provider, .google, .microsoft, .grants, .vendors].contains(page)
    }

    private var footer: some View {
        VStack(spacing: 12) {
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.negative)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if busy, page == .appConnect || page == .smtp {
                Text("Checking the login with your provider before saving.")
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkTertiary)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
            }

            if showsPrimary {
                Button {
                    Task { await primaryAction() }
                } label: {
                    Group {
                        if primaryBusy {
                            ProgressView().tint(WTheme.inkInverse)
                        } else {
                            HStack(spacing: 8) {
                                Text(primaryLabel)
                                    .contentTransition(.numericText())
                                if let icon = primaryIcon {
                                    Image(systemName: icon)
                                        .font(.system(size: 13.5, weight: .medium))
                                }
                            }
                        }
                    }
                }
                .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
                .disabled(!canAdvance)
                .allowsHitTesting(!primaryBusy)
                .animation(.easeOut(duration: 0.18), value: canAdvance)
                .animation(.snappy, value: primaryLabel)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if page == .done, warmupOffer == .offer {
                Button("Skip for now", action: onClose)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WTheme.inkSecondary)
                    .disabled(primaryBusy)
                    .transition(.opacity)
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 14)
        .animation(.spring(response: 0.42, dampingFraction: 0.86), value: showsPrimary)
        .animation(.easeOut(duration: 0.2), value: errorMessage != nil)
        .animation(.easeOut(duration: 0.2), value: warmupOffer)
    }

    private var primaryBusy: Bool { busy || warmupOffer == .starting }

    private func mailboxes(_ n: Int) -> String { "\(n) \(n == 1 ? "mailbox" : "mailboxes")" }

    private var primaryLabel: String {
        switch page {
        case .twoStep: return "It's on, continue"
        case .createPassword: return "I have it, continue"
        case .account, .imap: return "Continue"
        case .appConnect, .smtp: return "Connect mailbox"
        case .users, .vendorMailboxes:
            return picked.isEmpty ? "Pick mailboxes" : "Connect \(mailboxes(picked.count))"
        case .vendorKey: return vendorConnection == nil ? "Connect \(vendorEntry?.label ?? "vendor")" : "Save the new key"
        case .fileSource: return "Review"
        case .fileReview: return fileImportLabel
        case .running: return "Done"
        case .done:
            switch warmupOffer {
            case .offer, .starting: return "Start warmup"
            case .active, .failed: return "Done"
            }
        case .provider, .google, .microsoft, .grants, .vendors: return ""
        }
    }

    private var primaryIcon: String? {
        switch page {
        case .twoStep, .createPassword, .account, .imap, .fileSource: return "arrow.right"
        case .done: return warmupOffer == .offer ? "flame.fill" : nil
        default: return nil
        }
    }

    // MARK: - Provider

    private var googleGrantAvailable: Bool {
        grantConfig?.googleEnabled == true || (grants ?? []).contains { $0.provider == .google }
    }

    private var microsoftAvailable: Bool {
        grantConfig?.microsoftEnabled == true || (grants ?? []).contains { $0.provider == .microsoft }
    }

    private var providerPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("home", "Add a mailbox", "Pick who runs the inbox you send from, or bring in many at once.")

            VStack(spacing: 10) {
                choiceRow("google", title: "Google", sub: "Gmail and Google Workspace", index: 0) {
                    navigate(to: .google, route: .undecided)
                }

                choiceRow("microsoft", title: "Microsoft", sub: "Outlook.com and Microsoft 365", index: 1) {
                    navigate(to: .microsoft, route: .undecided)
                }

                choiceRow("other", title: "Other provider", sub: "Zoho, Yahoo, iCloud, Fastmail or any IMAP server", index: 2) {
                    navigate(to: .account, route: .other)
                }
            }

            sectionLabel("Many at once")
                .padding(.top, 24)
                .padding(.bottom, 10)
                .staggerIn(3)

            VStack(spacing: 10) {
                choiceRow("file", title: "Import mailboxes", sub: "A CSV, a spreadsheet or a pasted list. Server settings are found for you.", index: 4) {
                    fileFromGoogle = false
                    navigate(to: .fileSource, route: .file)
                }
                if catalog != nil {
                    choiceRow("vendor", title: "Inbox vendor", sub: "InboxKit, Zapmail, Mailforge and more. Paste an API key, pick mailboxes.", index: 5) {
                        navigate(to: .vendors, route: .vendor)
                    }
                    .transition(.opacity)
                }
            }

            if !cloudMailboxes.isEmpty {
                cloudSection
                    .padding(.top, 24)
                    .staggerIn(6)
            }

            HStack(spacing: 7) {
                Image(systemName: "lock")
                    .font(.system(size: 11, weight: .medium))
                Text("Passwords and keys are stored encrypted.")
                    .font(.system(size: 13))
            }
            .foregroundStyle(WTheme.inkTertiary)
            .padding(.top, 18)
            .staggerIn(7)
        }
    }

    private var cloudSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "cloud.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(WTheme.accent)
                Text("On your Warmbly Cloud workspace")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WTheme.inkTertiary)
            }
            .padding(.horizontal, 4)
            VStack(spacing: 0) {
                ForEach(Array(cloudMailboxes.enumerated()), id: \.element.id) { index, box in
                    if index > 0 { hairlineDivider(inset: 60) }
                    HStack(spacing: 12) {
                        MailboxAvatar(email: box.email, avatarURL: nil, brand: MailboxBrand(provider: box.provider, mailHost: nil), seed: box.id, size: 34, ring: WTheme.raised)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(box.email)
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(WTheme.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("Connected on the cloud")
                                .font(.system(size: 12.5))
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                        Spacer(minLength: 8)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                }
            }
            .connectCard()
            Button {
                cloudConnected = []
                pickingCloud = true
            } label: {
                Label(cloudMailboxes.count == 1 ? "Review and connect" : "Choose which to connect", systemImage: "tray.and.arrow.down")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(OutlineButtonStyle(size: .regular, fullWidth: true))
        }
        .sheet(isPresented: $pickingCloud, onDismiss: finishCloudPick) {
            NavigationStack {
                CloudMailboxPickerView { account in cloudConnected.append(account) }
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { pickingCloud = false } } }
            }
        }
    }

    /// Hands every mailbox the picker connected to the caller, then shows the last as this flow's result.
    private func finishCloudPick() {
        let connected = cloudConnected
        cloudConnected = []
        guard let last = connected.last else {
            Task { await loadSources() }
            return
        }
        let ids = Set(connected.map(\.id))
        cloudMailboxes.removeAll { box in connected.contains { $0.email.caseInsensitiveCompare(box.email) == .orderedSame } || ids.contains(box.id) }
        for account in connected.dropLast() { onConnected?(account) }
        route = .cloud
        finishConnect(last)
    }

    // MARK: - Google

    private var googlePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("google", "Connect Google", "Pick how Warmbly signs in. Personal @gmail.com addresses use an app password.")

            VStack(spacing: 10) {
                signInRow(.gmail, sub: "One Workspace mailbox. Sign in with Google and approve; no password to copy.", index: 0)

                if googleGrantAvailable {
                    choiceRow(
                        "grant",
                        title: "Whole Workspace domain",
                        sub: "A super admin authorizes Warmbly once, then you pick the mailboxes. No app passwords.",
                        pill: "Recommended",
                        index: 0
                    ) {
                        grantProvider = .google
                        navigate(to: .grants, route: .grant)
                    }
                } else if !sourcesLoaded {
                    loadingCard("Checking what this server supports…").staggerIn(0)
                }

                choiceRow(
                    "apppassword",
                    title: "App password",
                    sub: "One mailbox, in about two minutes. Works for any Gmail or Workspace account.",
                    index: 1
                ) {
                    navigate(to: .twoStep, route: .appPassword)
                }
            }

            HStack(spacing: 4) {
                Text("Have a list of app passwords?")
                    .foregroundStyle(WTheme.inkTertiary)
                Button("Import them") {
                    fileFromGoogle = true
                    navigate(to: .fileSource, route: .file)
                }
                .foregroundStyle(WTheme.accent)
            }
            .font(.system(size: 13.5, weight: .medium))
            .padding(.top, 16)
            .padding(.horizontal, 4)
            .staggerIn(3)
        }
    }

    // MARK: - Microsoft

    private var microsoftPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("microsoft", "Connect Microsoft", "Sign in one mailbox, or connect a whole Microsoft 365 organization through its administrator.")

            VStack(spacing: 10) {
                signInRow(.outlook, sub: "One mailbox: Outlook.com, Hotmail or Microsoft 365. Sign in and approve.", index: 0)

                if microsoftAvailable {
                    choiceRow(
                        "grant",
                        title: "Whole organization",
                        sub: "A Global Administrator approves Warmbly once, then you pick the mailboxes.",
                        index: 1
                    ) {
                        grantProvider = .microsoft
                        navigate(to: .grants, route: .grant)
                    }
                } else if !sourcesLoaded {
                    loadingCard("Checking what this server supports…").staggerIn(1)
                } else {
                    unavailableRow("grant", title: "Whole organization", sub: "Needs an admin connection this server doesn't have set up.", index: 1)
                }
            }

            note("If the organization only lets an administrator approve new apps, the sign-in says so. Connect the whole organization instead, or ask the administrator to approve Warmbly.")
                .padding(.top, 16)
                .staggerIn(2)
        }
    }

    @ViewBuilder
    private func signInRow(_ provider: MailboxOAuthProvider, sub: String, index: Int) -> some View {
        let mark = "signin-\(provider.rawValue)"
        if let refusal = oauthRefused[provider] {
            unavailableRow(mark, title: "Sign in with \(provider.label)", sub: refusal, index: index)
        } else {
            choiceRow(mark, title: signingIn == provider ? "Waiting for \(provider.label)…" : "Sign in with \(provider.label)",
                      sub: sub, pill: provider == .gmail ? nil : "Recommended", index: index) {
                Task { await runOAuth(provider) }
            }
        }
    }

    // MARK: - Google: app password

    private var twoStepPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("apppassword", "Turn on 2-Step Verification", "Google only issues app passwords on accounts that have it on.")
            numberedSteps([
                "Open the Google account's security page and find **2-Step Verification** under \"How you sign in to Google\".",
                "Turn it on with a phone prompt, an authenticator app or a text message. A security key alone is not enough.",
            ])
            linkButton("Open Google security", "https://myaccount.google.com/security")
                .padding(.top, 16)
                .staggerIn(1)
            note("Already on? Just continue. On Google Workspace an admin can require or block it, and an account in Advanced Protection can't have an app password at all.")
                .padding(.top, 16)
                .staggerIn(2)
        }
    }

    private var createPasswordPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("apppassword", "Create an app password", "A 16-letter password Google issues for one app.")
            numberedSteps([
                "Open the app passwords page. Google asks you to sign in again.",
                "Type **Warmbly** as the app name and tap **Create**.",
                "Copy the 16 letters it shows. Google shows them once; the spaces don't matter.",
            ])
            linkButton("Open app passwords", "https://myaccount.google.com/apppasswords")
                .padding(.top, 16)
                .staggerIn(1)
            note("No such page? 2-Step Verification is still off, or a Workspace admin has blocked app passwords.")
                .padding(.top, 16)
                .staggerIn(2)
        }
    }

    private var cleanedAppPassword: String { appPassword.filter { !$0.isWhitespace } }

    private var appConnectPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("apppassword", "Connect the mailbox", "Your address and the app password. Nothing else to type.")

            VStack(alignment: .leading, spacing: 14) {
                fieldBlock("Name") {
                    styledField("Alex Rivera", text: $name, field: .name) { focused = .email }
                        .textContentType(.name)
                }
                .staggerIn(0)
                fieldBlock("Email") {
                    styledField("alex@gmail.com", text: $email, field: .email) { focused = .appPassword }
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .staggerIn(1)
                fieldBlock("App password") {
                    styledField("xxxx xxxx xxxx xxxx", text: $appPassword, field: .appPassword, secure: true, submit: .done) {
                        Task { await primaryAction() }
                    }
                }
                .staggerIn(2)
                if !cleanedAppPassword.isEmpty, cleanedAppPassword.count != 16 {
                    Text("Google app passwords are 16 letters. This looks like something else, maybe the account password.")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: cleanedAppPassword.count == 16)

            serverSettingsCard(
                smtp: (KnownHost.gmail.smtpHost, KnownHost.gmail.smtpPort),
                imap: (KnownHost.gmail.imapHost, 993),
                footnote: "The address must be the one the Google account signs in with, not an alias. Deleting the app password in Google disconnects the mailbox."
            )
            .padding(.top, 20)
            .staggerIn(3)
        }
    }

    private func serverSettingsCard(smtp: (String, Int), imap: (String, Int), footnote: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(WTheme.positive)
                Text("Server settings, set for you")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WTheme.ink)
            }
            .padding(.bottom, 10)
            serverRow("SMTP", smtp.0, smtp.1)
            Rectangle().fill(WTheme.hairline).frame(height: 1).padding(.vertical, 8)
            serverRow("IMAP", imap.0, imap.1)
            Text(footnote)
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .connectCard()
    }

    private func serverRow(_ label: String, _ host: String, _ port: Int) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WTheme.inkSecondary)
                .frame(width: 38, alignment: .leading)
            Text(host)
                .font(.system(size: 13.5, design: .monospaced))
                .foregroundStyle(WTheme.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(":\(port)")
                .font(.system(size: 13.5, design: .monospaced))
                .foregroundStyle(WTheme.inkSecondary)
            Spacer(minLength: 4)
            Text(Self.security(forPort: port) == "tls" ? "SSL/TLS" : "STARTTLS")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(WTheme.inkTertiary)
        }
    }

    // MARK: - Other provider

    private var knownHost: KnownHost? { KnownHost.forEmail(trimmedEmail) }

    private var accountPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("other", "Your sending address", "The name and email recipients will see.")

            VStack(alignment: .leading, spacing: 14) {
                fieldBlock("Name") {
                    styledField("Alex Rivera", text: $name, field: .name) { focused = .email }
                        .textContentType(.name)
                }
                .staggerIn(0)
                fieldBlock("Email") {
                    styledField("alex@company.com", text: $email, field: .email, submit: .continue) {
                        Task { await primaryAction() }
                    }
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }
                .staggerIn(1)
                if let host = knownHost {
                    knownHostCard(host)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.86), value: knownHost)
        }
        .onAppear {
            if name.isEmpty { focusSoon(.name) }
        }
    }

    private func knownHostCard(_ host: KnownHost) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProviderMark(mark: host.mark, size: 22)
                Text(host.refusal == nil ? "\(host.label): server settings filled in" : host.label)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WTheme.ink)
            }
            if let refusal = host.refusal {
                Text(refusal)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let provider = host.oauth {
                    Button {
                        Task { await runOAuth(provider, loginHint: trimmedEmail) }
                    } label: {
                        if signingIn == provider {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Sign in with \(provider.label)")
                        }
                    }
                    .buttonStyle(OutlineButtonStyle(size: .regular))
                    .disabled(signingIn != nil)
                }
            } else if let url = host.appPasswordURL {
                Text("\(host.label) needs an app password, not your main login.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                linkButton("Create an app password", url)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(host.refusal == nil ? WTheme.raised : Tone.amber.background, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(host.refusal == nil ? WTheme.hairlineStrong : .clear, lineWidth: 1)
        )
    }

    private var imapPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("other", "Incoming mail", "IMAP keeps replies and inbox activity in sync.")

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    fieldBlock("Host") {
                        styledField("imap.example.com", text: $imapHost, field: .imapHost) { focused = .imapUser }
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    fieldBlock("Port") {
                        styledField("993", text: $imapPort, field: .imapPort)
                            .keyboardType(.numberPad)
                            .frame(width: 92)
                    }
                }
                .staggerIn(0)
                fieldBlock("Username") {
                    styledField("alex@company.com", text: $imapUsername, field: .imapUser) { focused = .imapPass }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .staggerIn(1)
                fieldBlock("Password", helper: knownHost?.appPasswordURL != nil
                    ? "The app password from \(knownHost?.label ?? "your provider")."
                    : "Usually an app password, not your main login.") {
                    styledField("App password", text: $imapPassword, field: .imapPass, secure: true, submit: .continue) {
                        Task { await primaryAction() }
                    }
                }
                .staggerIn(2)
            }
        }
        .onAppear {
            if imapUsername.isEmpty { imapUsername = trimmedEmail }
            focusSoon(imapHost.isEmpty ? .imapHost : .imapPass)
        }
    }

    private var smtpPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("other", "Outgoing mail", "The SMTP server your campaigns send through.")

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    fieldBlock("Host") {
                        styledField("smtp.example.com", text: $smtpHost, field: .smtpHost) { focused = .smtpPort }
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    fieldBlock("Port", helper: "465 or 587") {
                        styledField("587", text: $smtpPort, field: .smtpPort)
                            .keyboardType(.numberPad)
                            .frame(width: 92)
                    }
                }
                .staggerIn(0)

                Toggle(isOn: $sameLogin.animation(.spring(response: 0.4, dampingFraction: 0.85))) {
                    Text("Use the same login as IMAP")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                }
                .tint(WTheme.ink)
                .padding(.horizontal, 16)
                .frame(height: 54)
                .connectCard(radius: 14)
                .staggerIn(1)

                if !sameLogin {
                    fieldBlock("Username") {
                        styledField("alex@company.com", text: $smtpUsername, field: .smtpUser) { focused = .smtpPass }
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    fieldBlock("Password") {
                        styledField("App password", text: $smtpPassword, field: .smtpPass, secure: true, submit: .continue) {
                            Task { await primaryAction() }
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .onAppear {
            if smtpHost.isEmpty { focusSoon(.smtpHost) }
        }
    }

    // MARK: - Admin grant

    private var grantMark: String { "grant" }

    private var providerGrants: [MailboxGrant] {
        (grants ?? []).filter { $0.provider == grantProvider }
    }

    private var grantsPage: some View {
        let list = providerGrants
        let enabled = grantConfig?.enabled(grantProvider) == true
        let noun = grantProvider == .google ? "domain" : "organization"
        return VStack(alignment: .leading, spacing: 0) {
            header(
                grantMark,
                grantProvider == .google ? "Whole Workspace domain" : "Whole organization",
                list.isEmpty ? "Every mailbox on it connects at once, with no passwords." : "Pick the \(noun) to connect mailboxes from."
            )

            if !list.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { hairlineDivider(inset: 66) }
                        grantRow(item)
                    }
                }
                .connectCard()
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.bottom, 16)
                .staggerIn(0)
            }

            Group {
                if !enabled {
                    notSetUpCard
                } else if list.isEmpty {
                    setUpGrantCard
                } else {
                    Button {
                        settingUpGrant = true
                    } label: {
                        Label("Connect another \(noun)", systemImage: "plus")
                    }
                    .buttonStyle(OutlineButtonStyle(size: .regular))
                }
            }
            .staggerIn(1)
        }
    }

    private func grantRow(_ item: MailboxGrant) -> some View {
        let count = item.mailboxes ?? 0
        let on = chosen == "grant-\(item.id)"
        return Button {
            choose("grant-\(item.id)") { openGrant(item) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                frameTile(40) { ProviderMark(mark: item.provider.mark, size: 20) }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(item.name)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(WTheme.ink)
                            .lineLimit(1)
                        StatusPill(text: item.isActive ? "active" : "needs a check", tone: item.isActive ? .emerald : .rose)
                    }
                    Text("\(mailboxes(count)) connected")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkSecondary)
                    if let admin = item.adminEmail, !admin.isEmpty {
                        Text("Authorized by \(admin)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(WTheme.inkTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if !item.isActive {
                        Text(item.lastError ?? "The grant failed its last check. Its mailboxes are stopped until it works again.")
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.negative)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            Task { await checkGrant(item) }
                        } label: {
                            HStack(spacing: 6) {
                                if checkingGrant == item.id {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                                Text("Check again")
                            }
                        }
                        .buttonStyle(OutlineButtonStyle(size: .small))
                        .disabled(checkingGrant != nil)
                        .padding(.top, 4)
                    }
                }
                Spacer(minLength: 4)
                if item.isActive {
                    rowAccessory(on).padding(.top, 9)
                }
            }
            .padding(14)
            .background(on ? WTheme.fill : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoreRowPressStyle())
        .disabled(!item.isActive)
    }

    private var setUpGrantCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                IconTile(symbol: "checkmark.shield.fill", tone: .sky, size: 40)
                Text("Set it up once")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(WTheme.ink)
            }
            Text(grantProvider == .google
                ? "A super admin authorizes Warmbly in the Google Admin console, then proves the domain with a sign-in or a DNS record. After that, every mailbox on it connects from here."
                : "A Global Administrator approves Warmbly for the organization, here or through a link you send them. After that, every mailbox in it connects from here.")
                .font(.system(size: 14.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                settingUpGrant = true
            } label: {
                Text(grantProvider == .google ? "Set up the domain" : "Set up the organization")
            }
            .buttonStyle(OutlineButtonStyle(size: .regular))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .connectCard()
    }

    private var notSetUpCard: some View {
        let missing = grantConfig?.missing(grantProvider) ?? []
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                IconTile(symbol: "gearshape.fill", tone: .amber, size: 40)
                Text("Not set up on this server")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(WTheme.ink)
            }
            Text("Admin connections need settings only the person running this instance can add.")
                .font(.system(size: 14.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if !missing.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(missing, id: \.self) { key in
                        Text(key)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(WTheme.ink)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(WTheme.fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .connectCard()
    }

    private var usersPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header(
                grantMark,
                "Pick mailboxes",
                "Accounts on \(grant?.name ?? "this domain"). They connect through the grant: no passwords, nothing for each person to approve."
            )
            pickList(
                items: (users ?? []).map(PickItem.init),
                loading: users == nil,
                loadingText: grantProvider == .google ? "Asking Google for your directory…" : "Asking Microsoft for your organization's users…",
                retry: { Task { await loadUsers() } }
            )
        }
    }

    // MARK: - Inbox vendor

    private var vendorsPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("vendor", "Inbox vendor", linkVendors.isEmpty
                ? "Paste an API key from your vendor, then pick the mailboxes. Their logins come straight from the vendor."
                : "Link a workspace, or paste an API key from your vendor, then pick the mailboxes to bring in.")

            ForEach(linkVendors) { entry in
                linkVendorCard(entry)
                    .padding(.bottom, 16)
                    .staggerIn(0)
            }

            if !vendorConnections.isEmpty {
                sectionLabel("Your vendor accounts")
                    .padding(.bottom, 10)
                    .staggerIn(0)
                VStack(spacing: 0) {
                    ForEach(Array(vendorConnections.enumerated()), id: \.element.id) { index, conn in
                        if index > 0 { hairlineDivider(inset: 66) }
                        vendorConnectionRow(conn)
                    }
                }
                .connectCard()
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.bottom, 24)
                .staggerIn(1)
            }

            sectionLabel(vendorConnections.isEmpty ? "Pick your vendor" : "Connect another account")
                .padding(.bottom, 10)
                .staggerIn(2)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(Array(keyVendors.enumerated()), id: \.element.id) { index, entry in
                    vendorTile(entry)
                        .staggerIn(3 + index)
                }
            }
        }
    }

    private func vendorTile(_ entry: VendorCatalogEntry) -> some View {
        let mark = "vendor-\(entry.id)"
        let on = chosen == mark
        return Button {
            choose(mark) { openVendorKey(entry, updating: nil) }
        } label: {
            VStack(spacing: 10) {
                markView(mark, size: 46)
                    .matchedGeometryEffect(id: mark, in: hero)
                    .scaleEffect(on ? 1.1 : 1)
                Text(entry.label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(on ? WTheme.fill : WTheme.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(on ? WTheme.ink : WTheme.hairlineStrong, lineWidth: on ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(TapScaleStyle())
    }

    private var linkVendors: [VendorCatalogEntry] { (catalog ?? []).filter(\.isLink) }
    private var keyVendors: [VendorCatalogEntry] { (catalog ?? []).filter { !$0.isLink } }

    /// A vendor connected by approving Warmbly on its own site, never with a key form.
    private func linkVendorCard(_ entry: VendorCatalogEntry) -> some View {
        let linked = vendorConnections.contains { $0.vendor == entry.id && $0.isActive }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                markView("vendor-\(entry.id)", size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(entry.label)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(WTheme.ink)
                        StatusPill(text: "no API key", tone: .sky)
                        if linked { StatusPill(text: "linked", tone: .emerald) }
                    }
                    Text("Pick your workspace on \(entry.label) and approve Warmbly. Mailboxes connect through Google and Microsoft authorization, with no passwords.")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button {
                presentLink(entry)
            } label: {
                HStack(spacing: 8) {
                    if linking {
                        ProgressView().tint(WTheme.canvas)
                    } else {
                        Image(systemName: "link")
                    }
                    Text(linking ? "Waiting for \(entry.label)…" : linked ? "Link another workspace" : "Link \(entry.label)")
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WTheme.canvas)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(WTheme.ink, in: Capsule())
            }
            .buttonStyle(TapScaleStyle())
            .disabled(linking || !env.session.canAct(.manageEmails))
        }
        .padding(14)
        .connectCard()
    }

    private func vendorConnectionRow(_ conn: VendorConnection) -> some View {
        let on = chosen == "conn-\(conn.id)"
        let count = conn.mailboxes ?? 0
        return Button {
            choose("conn-\(conn.id)") {
                if conn.isActive {
                    openVendorConnection(conn)
                } else if conn.isLinked {
                    // A linked workspace has no key: it is linked again on GraphKit's page.
                    if conn.agencyConnectionID == nil, let entry = linkVendors.first(where: { $0.id == conn.vendor }) {
                        presentLink(entry, relinking: conn)
                    }
                } else if conn.agencyConnectionID == nil, let entry = (catalog ?? []).first(where: { $0.id == conn.vendor }) {
                    openVendorKey(entry, updating: conn)
                }
            }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                markView("vendor-\(conn.vendor)", size: 40)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(conn.label)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(WTheme.ink)
                            .lineLimit(1)
                        StatusPill(text: conn.isActive ? (conn.isLinked ? "linked" : "active") : (conn.isLinked ? "unlinked" : "key refused"),
                                   tone: conn.isActive ? .emerald : .rose)
                        if conn.agencyConnectionID != nil { StatusPill(text: "agency", tone: .sky) }
                    }
                    Text("\(mailboxes(count)) connected" + (conn.isLinked && conn.isActive ? (conn.autoAdd == true ? " · Auto-adds new mailboxes" : " · Auto-add off") : ""))
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkSecondary)
                    if !conn.isActive {
                        Text(conn.lastError ?? (conn.isLinked ? "This GraphKit workspace is no longer linked. Tap to link it again."
                                                : conn.agencyConnectionID != nil ? "The vendor refuses this key. Your agency updates it."
                                                : "The vendor no longer accepts this key. Tap to replace it."))
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.negative)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 4)
                rowAccessory(on).padding(.top, 9)
            }
            .padding(14)
            .background(on ? WTheme.fill : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoreRowPressStyle())
    }

    private var vendorKeyPage: some View {
        let entry = vendorEntry
        let label = entry?.label ?? "your vendor"
        return VStack(alignment: .leading, spacing: 0) {
            header(
                "vendor-\(entry?.id ?? "")",
                vendorConnection == nil ? "Connect \(label)" : "Replace the key",
                vendorConnection == nil
                    ? "Checked with \(label) before it's saved. Stored encrypted and never shown again."
                    : "The new key is checked with \(label) before it replaces the old one."
            )

            VStack(alignment: .leading, spacing: 14) {
                if vendorConnection == nil {
                    fieldBlock("Account name", helper: "Optional. Tells several \(label) accounts apart.") {
                        styledField(label, text: $vendorLabel, field: .vendorLabel)
                    }
                    .staggerIn(0)
                }
                ForEach(Array((entry?.fields ?? []).enumerated()), id: \.element.key) { index, field in
                    fieldBlock(field.label, helper: field.help) {
                        styledField(
                            field.required ? field.label : "\(field.label) (optional)",
                            text: Binding(
                                get: { vendorValues[field.key] ?? "" },
                                set: { vendorValues[field.key] = $0 }
                            ),
                            field: .vendorField(field.key),
                            secure: field.secret,
                            submit: .done
                        ) {
                            Task { await primaryAction() }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }
                    .staggerIn(index + 1)
                }
                if let help = entry?.keyHelpURL {
                    linkButton("Where to find it", help)
                        .staggerIn(4)
                }
            }
        }
    }

    private var vendorMailboxesPage: some View {
        let conn = vendorConnection
        let boxes = vendorMailboxes ?? []
        let microsoft = boxes.filter { $0.provider == "microsoft" && !$0.connected }.count
        let manyWorkspaces = Set(boxes.compactMap(\.workspace)).count > 1
        return VStack(alignment: .leading, spacing: 0) {
            header(
                "vendor-\(conn?.vendor ?? vendorEntry?.id ?? "")",
                "Pick mailboxes",
                "In \(conn?.label ?? "this account"). Each login is read from the vendor while the import runs."
            )
            if microsoft > 0 {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(WTheme.accent)
                    Text("\(microsoft) Microsoft \(microsoft == 1 ? "mailbox needs" : "mailboxes need") a Microsoft sign-in after the import, unless an admin grant covers the domain. Each mailbox page offers Reconnect for it.")
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WTheme.accentSoft, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(.bottom, 14)
                .staggerIn(0)
            }
            pickList(
                items: boxes.map { PickItem($0, showWorkspace: manyWorkspaces) },
                loading: vendorMailboxes == nil,
                loadingText: "Reading the mailboxes in \(conn?.label ?? "your account")…",
                retry: { Task { await loadVendorMailboxes() } }
            )
        }
    }

    // MARK: - File import

    /// The server's limits on an uploaded file and on a pasted list.
    private static let importMaxBytes = 10 << 20
    private static let pastedMaxBytes = 2 << 20

    private static let importTypes: [UTType] = [
        .commaSeparatedText, .tabSeparatedText, .plainText,
        UTType(filenameExtension: "xlsx") ?? .spreadsheet,
    ]

    private var fileSourcePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("file", "Import mailboxes", "A CSV or spreadsheet export, or a pasted list. Each domain's servers are found for you.")

            if fileDraft.outcomeUnknown {
                unknownOutcomeCard.padding(.bottom, 14)
            }

            fileCard
                .staggerIn(0)

            if fileDraft.file == nil {
                HStack(spacing: 10) {
                    Rectangle().fill(WTheme.hairlineStrong).frame(height: 1)
                    Text("or paste a list")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(WTheme.inkTertiary)
                        .fixedSize()
                    Rectangle().fill(WTheme.hairlineStrong).frame(height: 1)
                }
                .padding(.vertical, 18)
                .staggerIn(1)

                ZStack(alignment: .topLeading) {
                    if fileDraft.pasted.isEmpty {
                        Text(verbatim: "alex@acme.io, app-password\nmaya@acme.io, app-password")
                            .font(.system(size: 14.5, design: .monospaced))
                            .foregroundStyle(WTheme.inkTertiary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: Binding(get: { fileDraft.pasted }, set: { fileDraft.setPasted($0) }))
                        .font(.system(size: 14.5, design: .monospaced))
                        .foregroundStyle(WTheme.ink)
                        .scrollContentBackground(.hidden)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused, equals: .paste)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                }
                .frame(minHeight: 140)
                .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(focused == .paste ? WTheme.ink : WTheme.hairlineStrong, lineWidth: focused == .paste ? 1.5 : 1)
                )
                .staggerIn(2)

                note(fileDraft.pasted.utf8.count > Self.pastedMaxBytes
                     ? "The list is longer than 2 MB. Save it as a file and choose that instead."
                     : "One mailbox per line: the address, then its password. A header row is recognized on its own.")
                    .padding(.top, 10)
                    .padding(.horizontal, 4)
                    .staggerIn(3)
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.86), value: fileDraft.file?.filename)
    }

    private var fileCard: some View {
        let file = fileDraft.file
        let has = file != nil
        return Button {
            pickingFile = true
        } label: {
            HStack(spacing: 14) {
                IconTile(symbol: has ? "doc.text.fill" : "doc.badge.plus", tone: .emerald, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(file?.filename ?? "Choose a file")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(file.map { ByteCountFormatter.string(fromByteCount: Int64($0.data.count), countStyle: .file) + ", tap to change" }
                        ?? "CSV or XLSX. Vendor exports are recognized.")
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                }
                Spacer(minLength: 44)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(has ? Tone.emerald.background : WTheme.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(has ? Tone.emerald.color.opacity(0.35) : WTheme.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: has ? [] : [5, 4]))
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(TapScaleStyle())
        .overlay(alignment: .trailing) {
            if has {
                Button {
                    withAnimation(.snappy) { fileDraft.setFile(nil) }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(WTheme.inkTertiary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(TapScaleStyle())
                .accessibilityLabel("Remove file")
                .padding(.trailing, 6)
                .transition(.scale.combined(with: .opacity))
            }
        }
    }

    private var fileReviewPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("file", "Check the import", previewSubtitle)
            if let preview = fileDraft.preview {
                fileReviewTop(preview)
                fileReviewDetails(preview)
            } else if let error = fileDraft.previewError {
                errorCard(error) { Task { await fileDraft.runPreview(env.api, owner: currentOwner) } }
            } else {
                loadingCard("Reading the list and finding each domain's servers…")
            }
        }
        .task(id: env.session.currentOrgID) { await importDefaults.load(env) }
        .task(id: fileDraft.currentKey) { await refreshFilePreview() }
        .task(id: fileDomainTicket) { adoptFileDomains() }
    }

    /// Changes whenever the reviewed preview, its input or its owner does.
    private var fileDomainTicket: String {
        let key = fileDraft.currentKey
        return "\(key.input)|\(fileDraft.isFresh)|\(fileDraft.emailColumnRisky)|\(fileDraft.owner?.orgID ?? "")|\(fileDraft.preview?.domains?.count ?? -1)"
    }

    /// Domain choices follow the reviewed preview. A new input starts again; a risky email column offers none.
    private func adoptFileDomains() {
        guard fileDraft.isFresh, let preview = fileDraft.preview else { return }
        let domains = fileDraft.emailColumnRisky ? [] : (preview.domains ?? [])
        fileDomains.adopt(domains, owner: fileDraft.owner, source: "file:\(fileDraft.currentKey.input)")
        fileDomainsKey = fileDraft.currentKey
    }

    /// The reviewed choices for exactly the inputs on screen, or nil when they answer other inputs.
    private var reviewedFileDomains: MailboxImportDomainChoices? {
        if fileDraft.emailColumnRisky || fileDomains.usable.isEmpty { return MailboxImportDomainChoices() }
        guard fileDraft.isFresh, fileDomainsKey == fileDraft.currentKey, fileDomains.owner == fileDraft.owner else { return nil }
        return fileDomains.options
    }

    /// Counts, anything that holds the start back, and the columns.
    @ViewBuilder
    private func fileReviewTop(_ preview: MailboxImportPreview) -> some View {
        reviewSummary(preview.summary)
            .overlay(alignment: .topTrailing) {
                if fileDraft.previewing { ProgressView().controlSize(.small).padding(10) }
            }
            .staggerIn(0)
        if fileDraft.outcomeUnknown {
            unknownOutcomeCard.padding(.top, 12)
        } else if let error = fileDraft.previewError, !fileDraft.isFresh {
            errorCard(error) { Task { await fileDraft.runPreview(env.api, owner: currentOwner) } }
                .padding(.top, 12)
        }
        MailboxImportAllowanceNotice(allowance: fileDraft.preview?.allowance, newCount: fileDraft.newCount)
        MailboxImportColumnsCard(draft: fileDraft) { editingColumns = true }
            .padding(.top, 16)
            .staggerIn(1)
        if !fileDraft.mapsPassword {
            fieldBlock("Password for every mailbox", helper: "No column holds a password, so each mailbox signs in with this one. Hosts that only take an app password need that instead, and Microsoft 365 rows sign in after the import.") {
                styledField("Shared password", text: Binding(get: { fileDraft.sharedPassword }, set: { fileDraft.sharedPassword = $0 }),
                            field: .sharedPassword, secure: true, submit: .done)
            }
            .padding(.top, 18)
            .staggerIn(2)
        }
        if fileDraft.existingCount > 0 {
            MailboxImportExistingCard(draft: fileDraft)
                .padding(.top, 16)
                .staggerIn(3)
        }
    }

    /// Problems by cause, where each domain is hosted, the rows and the warmup choice.
    @ViewBuilder
    private func fileReviewDetails(_ preview: MailboxImportPreview) -> some View {
        if let issues = preview.issues, !issues.isEmpty {
            MailboxImportIssuesCard(issues: issues)
                .padding(.top, 16)
                .staggerIn(4)
        }
        if let domains = preview.domains, !domains.isEmpty, !fileDraft.emailColumnRisky {
            sectionLabel("Where they're hosted")
                .padding(.top, 22)
                .padding(.bottom, 10)
                .staggerIn(5)
            VStack(spacing: 0) {
                ForEach(Array(domains.prefix(showAllDomains ? domains.count : 8).enumerated()), id: \.element.domain) { index, domain in
                    if index > 0 { hairlineDivider(inset: 52) }
                    domainRow(domain)
                }
                if domains.count > 8 && !showAllDomains {
                    hairlineDivider(inset: 0)
                    Button("Show all \(domains.count) domains") { withAnimation(.snappy) { showAllDomains = true } }
                        .font(.system(size: 14, weight: .medium))
                        .buttonStyle(.borderless)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
            .connectCard()
            .staggerIn(5)
            if !fileDomains.usable.isEmpty {
                ImportDomainChoicesCard(model: fileDomains)
                    .padding(.top, 12)
                    .staggerIn(5)
            }
        }
        if !(preview.rows ?? []).isEmpty {
            MailboxImportRowsCard(draft: fileDraft)
                .padding(.top, 16)
                .staggerIn(6)
        }
        MailboxImportWarmupCard(defaults: importDefaults)
            .padding(.top, 16)
            .staggerIn(7)
    }

    /// The last start got no answer; nothing starts again until the member has looked.
    private var unknownOutcomeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Warmbly couldn't confirm the import started. It may be running already, so check Imports before starting it again.")
                .font(.system(size: 14))
                .foregroundStyle(WTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Imports") { showImports = true }
                .buttonStyle(OutlineButtonStyle(size: .regular))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tone.amber.background, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var previewSubtitle: String {
        guard let preview = fileDraft.preview else { return "Nothing connects until you start." }
        if fileDraft.newCount == 0 && fileDraft.existingCount > 0 {
            return fileDraft.existing == .update
                ? "Every address is already here, so this only updates existing mailboxes."
                : "Every address is already here, and Skip leaves them as they are."
        }
        let rows = "\(preview.summary.total) \(preview.summary.total == 1 ? "row" : "rows")"
        if let vendor = preview.vendor { return "A \(vendor.label) export, \(rows). Nothing connects until you start." }
        return "\(rows) read. Nothing connects until you start."
    }

    /// What the start button does with the reviewed list.
    private var fileImportLabel: String {
        if fileDraft.outcomeUnknown { return "Check before starting again" }
        guard fileDraft.isFresh else { return "Checking the list…" }
        let new = fileDraft.newCount
        let update = fileDraft.updateCount
        if new > 0 && update > 0 { return "Import \(new), update \(update)" }
        if update > 0 { return "Update \(mailboxes(update))" }
        if new > 0 { return "Import \(mailboxes(new))" }
        return "Nothing to import"
    }

    /// Everything the confirmed import will do, in the words the member agrees to.
    private var fileImportSummary: String {
        let d = fileDraft
        var parts: [String] = []
        if d.newCount > 0 {
            let signin = d.preview?.summary.needsSignin ?? 0
            parts.append("\(mailboxes(d.newCount)) will connect" + (signin > 0 ? ", \(signin) of them after a sign-in." : "."))
        }
        if d.updateCount > 0 {
            parts.append("\(mailboxes(d.updateCount)) already here get their row's password, servers and settings, replacing what's stored.")
        } else if d.existingCount > 0 {
            parts.append("\(mailboxes(d.existingCount)) already here stay as they are.")
        }
        if d.unusableCount > 0 { parts.append("\(d.unusableCount) \(d.unusableCount == 1 ? "row is" : "rows are") left out and reported.") }
        if !d.mapsPassword && !d.sharedPassword.isEmpty { parts.append("Rows without a password use the one you entered.") }
        let warmup = importDefaults.settings.sendable
        if warmup.warmup == true {
            let s = MailboxImportWarmup.suggested
            parts.append("Warmup starts on each at \(warmup.start ?? s.start) a day, up to \(warmup.max ?? s.max).")
        } else if warmup.warmup == false {
            parts.append("Warmup is turned off on each mailbox it touches.")
        }
        if d.hasHeader && d.saveMapping { parts.append("These columns are remembered for files with the same headers.") }
        if !d.emailColumnRisky { parts += fileDomains.summary }
        parts.append("It runs in the background; Imports shows its progress.")
        return parts.joined(separator: " ")
    }

    private struct Stat: Identifiable {
        var id: String { label }
        var label: String
        var value: Int
        var tone: Tone
    }

    private func reviewSummary(_ s: MailboxImportPreview.Summary) -> some View {
        let stats = [
            Stat(label: "Ready", value: s.ready, tone: .emerald),
            Stat(label: "Need a sign-in", value: s.needsSignin, tone: .sky),
            Stat(label: "Already here", value: s.existing, tone: .slate),
            Stat(label: "Can't import", value: s.invalid + s.duplicate, tone: .rose),
        ].filter { $0.value > 0 || $0.label == "Ready" }
        return HStack(alignment: .top, spacing: 0) {
            ForEach(Array(stats.enumerated()), id: \.element.id) { index, stat in
                if index > 0 {
                    Rectangle().fill(WTheme.hairline).frame(width: 1).padding(.vertical, 14)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(stat.value)")
                        .displayFont(26)
                        .foregroundStyle(WTheme.ink)
                        .contentTransition(.numericText())
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Circle().fill(stat.tone.color).frame(width: 6, height: 6)
                        Text(stat.label)
                            .font(.system(size: 12.5))
                            .foregroundStyle(WTheme.inkSecondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .connectCard()
        .animation(.snappy, value: s.ready)
    }

    private func domainRow(_ domain: MailboxImportPreview.Domain) -> some View {
        let brand = MailboxBrand(provider: nil, mailHost: domain.mailHost)
        return HStack(spacing: 12) {
            ProviderMark(mark: brand.mark, size: 24)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(domain.domain)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                Text([domain.label, mailboxes(domain.rows)].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            if domain.passwordAuth == "oauth_only" {
                StatusPill(text: "sign-in", tone: .sky)
            } else if domain.passwordAuth == "unsupported" {
                StatusPill(text: "unsupported", tone: .rose)
            } else if domain.passwordAuth == "app_password", let url = domain.appPasswordURL {
                Button("App password") { if let link = URL(string: url) { openURL(link) } }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(WTheme.accent)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    // MARK: - Picking mailboxes

    /// A mailbox offered by a grant's directory or a vendor account.
    private struct PickItem: Identifiable {
        var id: String
        var title: String
        var email: String
        var selectable: Bool
        var pill: String?
        var pillTone: Tone = .slate
        var hint: String?
        /// Left out of "Select all" but still picked by hand, like a domain's admin mailbox.
        var skipByDefault = false

        init(_ user: GrantDirectoryUser) {
            id = user.id
            title = user.name.isEmpty ? user.email : user.name
            email = user.email
            // A mailbox that signs in on its own can move onto the grant, as the grant's own directory allows.
            let moves = user.enabled && user.connected && user.upgrade == true
            selectable = user.selectable || moves
            if moves {
                pill = "own sign-in"; pillTone = .sky
            } else if user.connected {
                pill = "connected"; pillTone = .emerald
            } else if !user.enabled {
                pill = "suspended"; pillTone = .amber
            }
            hint = moves ? "Moves onto the grant, keeping its history" : nil
            // Moving is a deliberate choice, so Select all leaves it out.
            skipByDefault = moves
        }

        init(_ box: VendorMailbox, showWorkspace: Bool) {
            let status = (box.status ?? "").lowercased()
            let bad = ["suspend", "disabl", "inactive", "error", "fail", "block", "delet", "cancel", "expired"].contains { status.contains($0) }
            id = box.id
            title = box.name.isEmpty ? box.email : box.name
            email = box.email
            selectable = !box.connected && !bad
            if box.connected {
                pill = "connected"; pillTone = .emerald
            } else if bad {
                pill = status.replacingOccurrences(of: "_", with: " "); pillTone = .amber
            }
            var notes: [String] = []
            if selectable, box.authorizing == true { notes.append("Vendor still authorizing. It connects once that finishes") }
            if box.admin == true { notes.append("Domain admin. Only imported if you pick it") }
            if showWorkspace, let workspace = box.workspace, !workspace.isEmpty { notes.append(workspace) }
            hint = notes.isEmpty ? nil : notes.joined(separator: " · ")
            skipByDefault = box.admin == true && !box.connected
        }
    }

    @ViewBuilder
    private func pickList(items: [PickItem], loading: Bool, loadingText: String, retry: @escaping () -> Void) -> some View {
        if let listError {
            errorCard(listError, retry: retry)
        } else if loading {
            loadingCard(loadingText)
        } else {
            pickListBody(items)
        }
    }

    private func pickListBody(_ all: [PickItem]) -> some View {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let visible = q.isEmpty ? all : all.filter { $0.email.lowercased().contains(q) || $0.title.lowercased().contains(q) }
        let selectable = visible.filter(\.selectable)
        let bulk = selectable.filter { !$0.skipByDefault }
        let allPicked = !bulk.isEmpty && bulk.allSatisfy { picked.contains($0.id) }
        return VStack(alignment: .leading, spacing: 12) {
            if all.count > 8 {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundStyle(WTheme.inkTertiary)
                    TextField("Search mailboxes", text: $query)
                        .font(.system(size: 15.5))
                        .focused($focused, equals: .search)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(WTheme.fill, in: Capsule())
                .staggerIn(0)
            }

            HStack {
                Text("\(selectable.count) available")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WTheme.inkSecondary)
                    .contentTransition(.numericText())
                Spacer()
                if !bulk.isEmpty {
                    Button(allPicked ? "Clear" : "Select all") {
                        withAnimation(.snappy) {
                            if allPicked {
                                selectable.forEach { picked.remove($0.id) }
                            } else {
                                bulk.forEach { picked.insert($0.id) }
                            }
                        }
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(WTheme.accent)
                }
            }
            .padding(.horizontal, 4)
            .staggerIn(1)

            if visible.isEmpty {
                note(q.isEmpty ? "No mailboxes here yet." : "Nothing matches \"\(query)\".")
                    .padding(.horizontal, 4)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { hairlineDivider(inset: 60) }
                        pickRow(item)
                    }
                }
                .connectCard()
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .staggerIn(2)
            }

            if route == .vendor {
                vendorImportSettings
                    .padding(.top, 4)
                    .staggerIn(3)
            } else {
                grantImportSettings
                    .padding(.top, 4)
                    .staggerIn(3)
            }
            if !sourceDomains.usable.isEmpty {
                ImportDomainChoicesCard(model: sourceDomains) { Task { await sourceDomains.retry(pickedSourceDomains, api: env.api) } }
                    .padding(.top, 4)
                    .staggerIn(3)
            }
            if let limit = MailboxImportLimits.selectionIssue(picked.count) {
                note(limit)
                    .foregroundStyle(WTheme.negative)
                    .padding(.horizontal, 4)
            }
        }
        .task(id: sourceDomainKey) {
            // Waits for the picks to settle, then reads only domains not read yet.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await sourceDomains.load(pickedSourceDomains, owner: currentOwner, source: sourceDomainTag, api: env.api)
        }
    }

    private func pickRow(_ item: PickItem) -> some View {
        let on = picked.contains(item.id)
        return Button {
            guard item.selectable else { return }
            withAnimation(.snappy) {
                if on { picked.remove(item.id) } else { picked.insert(item.id) }
            }
        } label: {
            HStack(spacing: 12) {
                WAvatar(name: item.title, seed: item.email, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(item.selectable ? WTheme.ink : WTheme.inkSecondary)
                        .lineLimit(1)
                    Text(item.email)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let hint = item.hint {
                        Text(hint)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(WTheme.accent)
                    }
                }
                Spacer(minLength: 8)
                if let pill = item.pill {
                    StatusPill(text: pill, tone: item.pillTone)
                } else {
                    PickSquare(on: on)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(on ? WTheme.fill.opacity(0.7) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoreRowPressStyle())
        .disabled(!item.selectable)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// A vendor import's choices, the same the dashboard and the vendor account screen offer.
    private var vendorImportSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text("If a mailbox is already connected")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                Picker("If a mailbox is already connected", selection: $vendorExisting) {
                    Text("Update it").tag("update")
                    Text("Leave it").tag("skip")
                }
                .pickerStyle(.segmented)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .connectCard(radius: 14)
            MailboxImportWarmupCard(defaults: importDefaults)
            if vendorConnection?.isLinked == true, vendorConnection?.autoAdd == true {
                note("New mailboxes added to this GraphKit workspace later are imported on their own, with this workspace's default settings. Turn that off on the vendor account.")
                    .padding(.horizontal, 4)
            }
        }
        .task(id: env.session.currentOrgID) { await importDefaults.load(env) }
    }

    private var vendorImportSummary: String {
        let warmup: String
        switch importDefaults.settings.sendable.warmup {
        case .some(true): warmup = "Warmup starts on each."
        case .some(false): warmup = "Warmup is turned off on each."
        case .none: warmup = "Warmup stays as each mailbox has it."
        }
        let existing = vendorExisting == "skip" ? "Mailboxes already here are left as they are." : "Mailboxes already here are updated."
        return ([warmup, existing, "New mailboxes count toward the workspace's mailbox allowance and connect in the background."] + sourceDomains.summary).joined(separator: " ")
    }

    /// The grant import's warmup, the same card and remembered choices the grant's own directory screen offers.
    private var grantImportSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            if grantDefaults.loaded {
                MailboxImportWarmupCard(defaults: grantDefaults)
            } else {
                loadingCard("Reading your import settings…")
            }
        }
        .task(id: env.session.currentOrgID) { await loadGrantDefaults() }
    }

    /// Remembered choices, or warmup on for new mailboxes when nothing is remembered, as the grant screen does.
    private func loadGrantDefaults() async {
        await grantDefaults.load(env)
        guard grantDefaults.canWarmup, grantDefaults.loaded, !grantDefaults.hasSaved, grantDefaults.draft == nil else { return }
        let s = MailboxImportWarmup.suggested
        grantDefaults.edit { $0 = MailboxImportWarmup(warmup: true, start: s.start, max: s.max, increase: s.increase, replyRate: s.replyRate) }
        grantDefaults.rememberNext = false
    }

    /// The picked mailboxes' domains, from the list on screen.
    private var pickedSourceDomains: [String] {
        let domainOf = { (email: String) in String(email.split(separator: "@").last ?? "").lowercased() }
        switch route {
        case .grant:
            return Set((users ?? []).filter { picked.contains($0.id) }.map { domainOf($0.email) }).sorted()
        case .vendor:
            return Set((vendorMailboxes ?? []).filter { picked.contains($0.id) }.map { ($0.domain ?? "").isEmpty ? domainOf($0.email) : ($0.domain ?? "").lowercased() }).sorted()
        default:
            return []
        }
    }

    /// One grant or vendor account; another one starts the domain choices again.
    private var sourceDomainTag: String {
        route == .grant ? "grant:" + (grant?.id ?? "") : "vendor:" + (vendorConnection?.id ?? "")
    }

    private var sourceDomainKey: String {
        sourceDomainTag + "|" + (currentOwner?.orgID ?? "") + "|" + pickedSourceDomains.joined(separator: ",")
    }

    /// The reviewed choices for the picked mailboxes' domains, for this member and workspace only.
    private func reviewedSourceDomains(_ owner: WorkspaceOwner) -> (choices: MailboxImportDomainChoices, dnsLeft: Int) {
        guard sourceDomains.owner == owner, sourceDomains.source == sourceDomainTag else { return (MailboxImportDomainChoices(), 0) }
        let domains = Set(pickedSourceDomains)
        let reviewed = sourceDomains.infos.filter { domains.contains($0.domain) }
        return (sourceDomains.picks.options(reviewed), sourceDomains.picks.dnsFollowUps(reviewed))
    }

    /// Picked accounts that already sign in on their own and move onto the grant.
    private var pickedMoving: Int {
        (users ?? []).filter { picked.contains($0.id) && $0.connected && $0.upgrade == true }.count
    }

    private var grantImportSummary: String {
        let moving = pickedMoving
        let fresh = picked.count - moving
        var parts: [String] = []
        if fresh > 0 { parts.append("\(mailboxes(fresh)) \(fresh == 1 ? "connects" : "connect") through the grant on \(grant?.name ?? "this domain").") }
        if moving > 0 { parts.append("\(mailboxes(moving)) \(moving == 1 ? "moves" : "move") onto the grant, keeping \(moving == 1 ? "its" : "their") history.") }
        switch grantDefaults.settings.sendable.warmup {
        case .some(true):
            let s = grantDefaults.settings
            parts.append("Warmup starts on each at \(s.start ?? MailboxImportWarmup.suggested.start) a day, up to \(s.max ?? MailboxImportWarmup.suggested.max).")
        case .some(false): parts.append("Warmup is turned off on each.")
        case .none: parts.append("Warmup stays as each mailbox has it.")
        }
        if fresh > 0 { parts.append("New mailboxes count toward the workspace's mailbox allowance and connect in the background.") }
        parts += sourceDomains.summary
        return parts.joined(separator: " ")
    }

    // MARK: - Running import

    private var runningMark: String {
        switch route {
        case .grant: return grantMark
        case .vendor: return "vendor-\(vendorConnection?.vendor ?? vendorEntry?.id ?? "")"
        default: return "file"
        }
    }

    private var importSubtitle: String {
        guard let job, !job.isRunning else { return "The import keeps going if you close it." }
        if job.count("failed") > 0 || job.count("needs_signin") > 0 {
            return "Some mailboxes need your attention. Check the details below."
        }
        if job.count("updated") > 0 && job.count("connected") == 0 {
            return "Existing mailboxes were updated. No new mailboxes were added."
        }
        return job.count("connected") > 0 ? "You can find the connected mailboxes in your mailbox list." : "No new mailboxes were added."
    }

    private var runningPage: some View {
        let current = job
        let total = current?.total ?? picked.count
        let finished = current?.finished ?? 0
        let running = current?.isRunning ?? true
        return VStack(alignment: .leading, spacing: 0) {
            header(
                running ? runningMark : "done",
                running ? "Importing \(mailboxes(total))" : (current?.status == "cancelled" ? "Import stopped" : "Import complete"),
                importSubtitle
            )

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(finished)")
                        .displayFont(38)
                        .foregroundStyle(WTheme.ink)
                        .contentTransition(.numericText())
                    Text("of \(total)")
                        .font(.system(size: 15))
                        .foregroundStyle(WTheme.inkSecondary)
                    Spacer()
                    if running {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(.white, WTheme.positive)
                            .transition(.scale(scale: 0.4).combined(with: .opacity))
                    }
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(WTheme.fill)
                        Capsule()
                            .fill(running ? WTheme.ink : WTheme.positive)
                            .frame(width: max(8, proxy.size.width * CGFloat(finished) / CGFloat(max(total, 1))))
                    }
                }
                .frame(height: 6)

                if let current {
                    VStack(spacing: 8) {
                        outcomeRow("Connected", current.count("connected"), .emerald)
                        outcomeRow("Updated", current.count("updated"), .emerald)
                        outcomeRow("Waiting for a sign-in", current.count("needs_signin"), .sky)
                        outcomeRow("Failed", current.count("failed"), .rose)
                        outcomeRow("Skipped", current.count("skipped"), .slate)
                        outcomeRow("Cancelled", current.count("cancelled"), .slate)
                    }
                }
            }
            .padding(16)
            .connectCard()
            .animation(.spring(response: 0.5, dampingFraction: 0.85), value: finished)
            .animation(.spring(response: 0.5, dampingFraction: 0.8), value: running)
            .staggerIn(0)

            if let causes = current?.causes, !causes.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(causes, id: \.self) { cause in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(cause.title) (\(cause.count))")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(WTheme.ink)
                            Text(cause.fix)
                                .font(.system(size: 13))
                                .foregroundStyle(WTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .connectCard()
                .padding(.top, 12)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if let pollProblem {
                VStack(alignment: .leading, spacing: 10) {
                    Text(pollProblem)
                        .font(.system(size: 14))
                        .foregroundStyle(WTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Check again") { pollAttempt += 1 }
                        .buttonStyle(OutlineButtonStyle(size: .regular))
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Tone.amber.background, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.top, 12)
            }

            if let sentDomains, let next = MailboxImportFollowUp.text(sentDomains.choices, dnsLeft: sentDomains.dnsLeft) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(next)
                        .font(.system(size: 14))
                        .foregroundStyle(WTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Sending domains") { showSendingDomains = true }
                        .buttonStyle(OutlineButtonStyle(size: .regular))
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .connectCard()
                .padding(.top, 12)
            }

            Button("Open Imports") { showImports = true }
                .font(.system(size: 14, weight: .medium))
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.top, 8)
        }
    }

    @ViewBuilder
    private func outcomeRow(_ label: String, _ count: Int, _ tone: Tone) -> some View {
        if count > 0 || label == "Connected" {
            HStack(spacing: 8) {
                Circle().fill(tone.color).frame(width: 7, height: 7)
                Text(label)
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
                Spacer()
                Text("\(count)")
                    .font(.system(size: 14, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.ink)
                    .contentTransition(.numericText())
            }
        }
    }

    // MARK: - Done (one mailbox)

    private var donePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("done", "Mailbox connected", "Syncing has started. It's in your mailbox list already.")

            if let account = connectedAccount {
                HStack(spacing: 12) {
                    MailboxAvatar(email: account.email, avatarURL: account.avatarURL, brand: account.brand, seed: account.id, size: 42, ring: WTheme.raised)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(account.email)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(WTheme.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(account.providerLabel)
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.white, WTheme.positive)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .connectCard()
                .padding(.bottom, 12)
                .staggerIn(0)
            }

            warmupBlock
                .staggerIn(1)
        }
    }

    private var warmupBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                IconTile(symbol: "flame.fill", tone: .orange, size: 42)
                VStack(alignment: .leading, spacing: 4) {
                    Text(warmupOffer == .active ? "Warming up" : "Start warming up")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                        .contentTransition(.opacity)
                    if warmupOffer == .active {
                        StatusPill(text: "warming", tone: .orange, pulsing: true)
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                Spacer(minLength: 8)
                if warmupOffer == .active {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.white, Tone.orange.color)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                }
            }

            Text(warmupOffer == .active
                ? "This mailbox is building sender reputation. Track its progress from the mailbox list."
                : "Builds sender reputation before campaigns. Starts at 10 a day and ramps automatically.")
                .font(.system(size: 13.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if case let .failed(message) = warmupOffer {
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.negative)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .connectCard()
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: warmupOffer)
    }

    // MARK: - Field primitives

    private func fieldBlock(_ label: String, helper: String? = nil, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.inkSecondary)
            content()
            if let helper {
                Text(helper)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func styledField(
        _ placeholder: String,
        text: Binding<String>,
        field: Field,
        secure: Bool = false,
        submit: SubmitLabel = .next,
        onSubmit: @escaping () -> Void = {}
    ) -> some View {
        Group {
            if secure {
                SecureField(placeholder, text: text)
            } else {
                TextField(placeholder, text: text)
            }
        }
        .focused($focused, equals: field)
        .submitLabel(submit)
        .onSubmit(onSubmit)
        .font(.system(size: 16))
        .foregroundStyle(WTheme.ink)
        .padding(.horizontal, 16)
        .frame(height: 52)
        .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(focused == field ? WTheme.ink : WTheme.hairlineStrong, lineWidth: focused == field ? 1.5 : 1)
        )
        .animation(.easeOut(duration: 0.18), value: focused)
    }

    // MARK: - Flow

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespaces) }
    private var emailLooksValid: Bool { trimmedEmail.contains("@") && trimmedEmail.contains(".") }

    private var canAdvance: Bool {
        switch page {
        case .provider, .google, .microsoft, .grants, .vendors:
            return false
        case .twoStep, .createPassword, .running, .done:
            return true
        case .appConnect:
            return !trimmedName.isEmpty && emailLooksValid && !cleanedAppPassword.isEmpty
        case .account:
            return trimmedName.count >= 2 && emailLooksValid && knownHost?.refusal == nil
        case .imap:
            return !imapHost.trimmingCharacters(in: .whitespaces).isEmpty
                && (Int(imapPort) ?? 0) > 0
                && !imapPassword.isEmpty
        case .smtp:
            let port = Int(smtpPort) ?? 0
            return !smtpHost.trimmingCharacters(in: .whitespaces).isEmpty
                && (port == 465 || port == 587)
                && (sameLogin || (!smtpUsername.isEmpty && !smtpPassword.isEmpty))
        case .users:
            return !picked.isEmpty && grantDefaults.loaded && grantDefaults.settings.issue == nil
                && MailboxImportLimits.selectionIssue(picked.count) == nil && sourceDomains.issue == nil
        case .vendorMailboxes:
            return !picked.isEmpty && importDefaults.loaded && importDefaults.settings.issue == nil
                && MailboxImportLimits.selectionIssue(picked.count) == nil && sourceDomains.issue == nil
        case .vendorKey:
            return (vendorEntry?.fields ?? []).allSatisfy {
                !$0.required || !(vendorValues[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            }
        case .fileSource:
            return fileDraft.hasInput && fileDraft.pasted.utf8.count <= Self.pastedMaxBytes && currentOwner != nil && env.session.canAct(.manageEmails)
        case .fileReview:
            if fileDraft.outcomeUnknown { return !fileDraft.sending }
            return fileDraft.blocker == nil && !fileDraft.sending && importDefaults.settings.issue == nil
                && currentOwner != nil && currentOwner == fileDraft.owner && env.session.canAct(.manageEmails)
                && (fileDraft.emailColumnRisky || fileDomains.issue == nil) && reviewedFileDomains != nil
        }
    }

    /// Focuses a field once the step has slid in, so the keyboard doesn't fight the push.
    private func focusSoon(_ field: Field) {
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            focused = field
        }
    }

    /// Moves forward onto `target` under `route`.
    private func navigate(to target: Page, route next: Route) {
        focused = nil
        direction = 1
        withAnimation(Self.push) {
            route = next
            page = target
            scroll.scrollTo(edge: .top)
        }
    }

    private func goTo(_ target: Page) {
        focused = nil
        let path = pagePath
        let from = path.firstIndex(of: page) ?? 0
        let to = path.firstIndex(of: target) ?? 0
        direction = to >= from ? 1 : -1
        withAnimation(Self.push) {
            page = target
            scroll.scrollTo(edge: .top)
        }
    }

    private func goBack() {
        errorMessage = nil
        let path = pagePath
        guard let index = path.firstIndex(of: page), index > 0 else { return }
        let previous = path[index - 1]
        // Leaving the file import forgets the list and any password typed for it.
        if route == .file, previous == .provider || previous == .google { fileDraft.discard() }
        focused = nil
        direction = -1
        withAnimation(Self.push) {
            page = previous
            scroll.scrollTo(edge: .top)
            if previous == .provider || previous == .google || previous == .microsoft { route = .undecided }
            if previous == .vendors { vendorViaKey = false }
        }
    }

    private func primaryAction() async {
        guard canAdvance, !primaryBusy else { return }
        errorMessage = nil
        switch page {
        case .provider, .google, .microsoft, .grants, .vendors:
            break
        case .twoStep:
            goTo(.createPassword)
        case .createPassword:
            goTo(.appConnect)
        case .appConnect:
            await submitAppPassword()
        case .account:
            fillKnownHost()
            goTo(.imap)
        case .imap:
            goTo(.smtp)
        case .smtp:
            await submitSMTP()
        case .users, .vendorMailboxes:
            await reviewSourceImport()
        case .vendorKey:
            await saveVendorKey()
        case .fileSource:
            await previewFileImport()
        case .fileReview:
            if fileDraft.outcomeUnknown { confirmingUnknownRetry = true } else { await reviewFileImport() }
        case .running:
            onClose()
        case .done:
            switch warmupOffer {
            case .offer: await startWarmup()
            case .active, .failed: onClose()
            case .starting: break
            }
        }
    }

    private func showError(_ error: Error) {
        showError((error as? APIError)?.errorDescription ?? error.localizedDescription)
    }

    private func showError(_ message: String) {
        withAnimation(.easeOut(duration: 0.2)) { errorMessage = message }
        errorPulse += 1
    }

    private func finishConnect(_ account: EmailAccount) {
        connectedAccount = account
        onConnected?(account)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        goTo(.done)
    }

    private func startedImport(_ started: MailboxImportJob, scope: MailboxFileImportDraft.Scope?) {
        job = started
        jobScope = scope
        onImported?()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        goTo(.running)
    }

    /// Fills the servers in for a known host, and again when the domain changes.
    private func fillKnownHost() {
        let domain = trimmedEmail.split(separator: "@").last.map(String.init)?.lowercased()
        guard let host = knownHost, host.refusal == nil, filledFor != domain else { return }
        imapHost = host.imapHost
        imapPort = "993"
        smtpHost = host.smtpHost
        smtpPort = String(host.smtpPort)
        imapUsername = trimmedEmail
        filledFor = domain
    }

    static func security(forPort port: Int) -> String {
        port == 465 || port == 993 ? "tls" : "starttls"
    }

    // MARK: - Network

    private struct DataList<T: Decodable & Sendable>: Decodable, Sendable { var data: [T] }

    /// The member, workspace (possibly none yet), access, server and sign-in a source read answers for.
    private struct SourceScope: Equatable {
        var userID: String?
        var orgID: String?
        var canManage: Bool
        var operatorAllowed: Bool
        var origin: String
        var identity: Int
    }

    private struct LoadedSources: Sendable {
        var config: MailboxGrantConfig?
        var grants: DataList<MailboxGrant>?
        var catalog: DataList<VendorCatalogEntry>?
        var connections: DataList<VendorConnection>?
        var cloud: DataList<CloudWorkspaceMailbox>?
    }

    /// Changes whenever the source lists may belong to someone or somewhere else.
    private var sourceScopeKey: String {
        let canManage = env.session.canAct(.manageEmails)
        return "\(env.session.user?.id ?? "")|\(env.session.currentOrgID ?? "")|\(canManage)|\(env.session.cloudOperator.allowed && canManage)|\(APIClient.originKey())"
    }

    private func currentSourceScope() async -> SourceScope {
        let identity = await env.api.identity
        let canManage = env.session.canAct(.manageEmails)
        // An operator route: asked only for an administrator whose session verified a second factor.
        return SourceScope(userID: env.session.user?.id, orgID: env.session.currentOrgID, canManage: canManage,
                           operatorAllowed: env.session.cloudOperator.allowed && canManage,
                           origin: APIClient.originKey(), identity: identity)
    }

    nonisolated private static func readSources(_ api: APIClient, cloud operatorAllowed: Bool) async -> LoadedSources {
        async let config: MailboxGrantConfig? = try? api.get("emails/grants/config")
        async let grantList: DataList<MailboxGrant>? = try? api.get("emails/grants")
        async let catalogList: DataList<VendorCatalogEntry>? = try? api.get("emails/vendors/catalog")
        async let connections: DataList<VendorConnection>? = try? api.get("emails/vendors")
        async let cloud: DataList<CloudWorkspaceMailbox>? = operatorAllowed ? (try? api.get("cloud-link/workspace-mailboxes")) : nil
        return await LoadedSources(config: config, grants: grantList, catalog: catalogList, connections: connections, cloud: cloud)
    }

    /// Reads the sources for the member, workspace, access, server and sign-in now; only the newest read for an unchanged one lands.
    private func loadSources() async {
        sourcesTicket += 1
        let ticket = sourcesTicket
        let scope = await currentSourceScope()
        guard ticket == sourcesTicket else { return }
        if let held = sourcesScope, held != scope { clearSources() }
        let api = env.api
        let loaded = await WorkspaceContext.$identity.withValue(scope.identity) {
            await WorkspaceContext.$origin.withValue(scope.origin) {
                await Self.readSources(api, cloud: scope.operatorAllowed)
            }
        }
        let now = await currentSourceScope()
        guard ticket == sourcesTicket, now == scope else { return }
        withAnimation(.easeOut(duration: 0.25)) {
            sourcesScope = scope
            grantConfig = loaded.config
            grants = loaded.grants?.data ?? []
            if let entries = loaded.catalog?.data, !entries.isEmpty { catalog = entries }
            vendorConnections = loaded.connections?.data ?? []
            cloudMailboxes = loaded.cloud?.data ?? []
            sourcesLoaded = true
        }
    }

    /// Forgets every list read for another member, workspace, access level, server or sign-in.
    private func clearSources() {
        sourcesScope = nil
        grantConfig = nil
        grants = nil
        catalog = nil
        vendorConnections = []
        cloudMailboxes = []
        sourcesLoaded = false
    }

    /// The member, workspace, access or server changed: the old lists, picks and typed vendor keys go, and the lists are read again.
    private func sourceScopeChanged(leave: Bool) {
        sourcesTicket += 1
        clearSources()
        defer { Task { await loadSources() } }
        guard leave else { return }
        grant = nil
        users = nil
        vendorConnection = nil
        vendorMailboxes = nil
        vendorValues = [:]
        vendorLabel = ""
        resetPick()
        if [.grants, .users, .vendors, .vendorKey, .vendorMailboxes].contains(page) {
            focused = nil
            direction = -1
            withAnimation(Self.push) {
                route = .undecided
                page = .provider
                scroll.scrollTo(edge: .top)
            }
        }
    }

    /// The import on screen started under another member, workspace, server or sign-in: stop showing it here.
    private func dropForeignJob() {
        guard job != nil, job?.id != "debug" else { return }
        job = nil
        jobScope = nil
        pollProblem = nil
        guard page == .running else { return }
        direction = -1
        withAnimation(Self.push) {
            route = .undecided
            page = .provider
            scroll.scrollTo(edge: .top)
        }
        showError("Your sign-in or workspace changed, so this import's progress isn't shown here. It keeps running where it started.")
    }

    /// One mailbox through the provider's own sign-in, in the system sheet.
    private func runOAuth(_ provider: MailboxOAuthProvider, loginHint: String? = nil) async {
        guard signingIn == nil, !busy else { return }
        focused = nil
        errorMessage = nil
        signingIn = provider
        defer { signingIn = nil }
        do {
            let account = try await MailboxSignIn.connect(env.api, provider: provider, loginHint: loginHint)
            oauthProvider = provider
            route = .oauth
            finishConnect(account)
        } catch WorkspaceOAuth.Failure.cancelled {
            return
        } catch {
            let message = MailboxSignIn.message(error, provider: provider)
            if MailboxSignIn.isUnavailable(error) {
                withAnimation(.snappy) { oauthRefused[provider] = message }
            }
            showError(message)
        }
    }

    private func checkGrant(_ item: MailboxGrant) async {
        checkingGrant = item.id
        defer { checkingGrant = nil }
        do {
            let fresh: MailboxGrant = try await env.api.post("emails/grants/\(item.id)/check")
            withAnimation(.snappy) {
                grants = (grants ?? []).map { $0.id == fresh.id ? fresh : $0 }
            }
        } catch {
            showError(error)
        }
    }

    private func resetPick() {
        picked = []
        query = ""
        listError = nil
    }

    private func openGrant(_ item: MailboxGrant) {
        guard item.isActive else { return }
        if grant?.id != item.id {
            users = nil
            grantConnect = nil
            resetPick()
        }
        grant = item
        goTo(.users)
        if users == nil { Task { await loadUsers() } }
    }

    private func loadUsers() async {
        guard let grant, let owner = currentOwner else { return }
        listError = nil
        do {
            let list: DataList<GrantDirectoryUser> = try await env.api.get("emails/grants/\(grant.id)/users")
            // Another grant, a vendor list, member or workspace owns the screen now.
            guard currentOwner == owner, route == .grant, self.grant?.id == grant.id else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                users = list.data
                let choosable = Set(list.data.filter { PickItem($0).selectable }.map(\.id))
                picked.formIntersection(choosable)
            }
        } catch is CancellationError {
            return
        } catch {
            guard currentOwner == owner, route == .grant, self.grant?.id == grant.id else { return }
            listError = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// The grant or vendor import request as the screen stands; picks no longer offered are cleared so the member confirms again.
    private func sourceRequest(_ owner: WorkspaceOwner) throws -> SourceRequest {
        guard sourceDomains.covers(pickedSourceDomains, owner: owner, source: sourceDomainTag) else {
            throw WorkspaceIssue("Still reading the picked mailboxes' domains. Try again in a moment; nothing was sent.")
        }
        if let issue = sourceDomains.issue { throw WorkspaceIssue(issue) }
        let domains = reviewedSourceDomains(owner)
        let sent = SentDomains(choices: domains.choices, dnsLeft: domains.dnsLeft)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        switch route {
        case .grant:
            guard let grant, grant.isActive, let users else { throw WorkspaceIssue("The grant's directory isn't loaded. Nothing was sent.") }
            guard grantDefaults.loaded, grantDefaults.settings.issue == nil else { throw WorkspaceIssue(grantDefaults.settings.issue ?? "Still reading your import settings.") }
            let ids = try eligiblePicks(Set(users.filter { PickItem($0).selectable }.map(\.id)))
            let warmup = grantDefaults.settings.sendable
            var options = MailboxFileImportOptions(onExisting: "update", settings: warmup)
            options.apply(domains.choices)
            guard let data = try? encoder.encode(GrantImportRequest(userIDs: ids, options: options)) else { throw WorkspaceIssue("Nothing was sent.") }
            return SourceRequest(route: .grant, sourceID: grant.id, path: "emails/grants/\(grant.id)/connect", body: data,
                                 count: ids.count, warmup: warmup, sent: sent)
        case .vendor:
            guard let conn = vendorConnection, let boxes = vendorMailboxes else { throw WorkspaceIssue("The vendor account's mailboxes aren't loaded. Nothing was sent.") }
            guard importDefaults.loaded, importDefaults.settings.issue == nil else { throw WorkspaceIssue(importDefaults.settings.issue ?? "Still reading your import settings.") }
            let ids = try eligiblePicks(Set(boxes.filter { PickItem($0, showWorkspace: false).selectable }.map(\.id)))
            let warmup = importDefaults.settings.sendable
            let body = MailboxVendorImportBody(mailboxIDs: ids, options: .init(onExisting: vendorExisting, settings: warmup, domains: domains.choices))
            guard let data = try? encoder.encode(body) else { throw WorkspaceIssue("Nothing was sent.") }
            return SourceRequest(route: .vendor, sourceID: conn.id, path: "emails/vendors/\(conn.id)/import", body: data,
                                 count: ids.count, warmup: warmup, sent: sent)
        default:
            throw WorkspaceIssue("Nothing was sent.")
        }
    }

    /// The picks, all still offered by the list on screen; a pick that left it is cleared and refused, never dropped silently.
    private func eligiblePicks(_ offered: Set<String>) throws -> [String] {
        let ids = picked.filter(offered.contains).sorted()
        let gone = picked.count - ids.count
        if gone > 0 {
            picked.formIntersection(offered)
            throw WorkspaceIssue("\(mailboxes(gone)) you picked \(gone == 1 ? "isn't" : "aren't") available to add any more, so \(gone == 1 ? "it was" : "they were") cleared. Review the picks; nothing was sent.")
        }
        guard !ids.isEmpty else { throw WorkspaceIssue("Pick at least one mailbox. Nothing was sent.") }
        if let limit = MailboxImportLimits.selectionIssue(ids.count) { throw WorkspaceIssue(limit) }
        return ids
    }

    /// Freezes what the grant or vendor confirmation shows, for this member, workspace, server and sign-in.
    private func reviewSourceImport() async {
        guard !busy, let owner = currentOwner else { return }
        guard env.session.canAct(.manageEmails) else {
            showError("Adding mailboxes needs the Manage mailboxes permission in this workspace.")
            return
        }
        let identity = await env.api.identity
        guard currentOwner == owner, page == .users || page == .vendorMailboxes else { return }
        do {
            let request = try sourceRequest(owner)
            let summary = request.route == .grant ? grantImportSummary : vendorImportSummary
            sourceReview = SourceReview(request: request, owner: owner, origin: APIClient.originKey(), identity: identity, summary: summary)
            if request.route == .grant { confirmingGrantConnect = true } else { confirmingVendorImport = true }
        } catch {
            showError(error)
        }
    }

    /// Sends the reviewed import only while the screen, member, workspace, server, sign-in and role still make exactly it.
    private func submitReviewed(_ review: SourceReview) async {
        guard !busy else { return }
        sourceReview = nil
        guard env.session.canAct(.manageEmails) else {
            showError("Adding mailboxes needs the Manage mailboxes permission in this workspace. Nothing was sent.")
            return
        }
        let identity = await env.api.identity
        guard currentOwner == review.owner, APIClient.originKey() == review.origin, identity == review.identity else {
            showError("Your sign-in, server or workspace changed since you reviewed this, so nothing was sent. Review it again here.")
            return
        }
        let now: SourceRequest
        do {
            now = try sourceRequest(review.owner)
        } catch {
            showError(error)
            return
        }
        guard now == review.request else {
            showError("The picks, their domain choices or the import settings changed since you reviewed them, so nothing was sent. Review and confirm again.")
            return
        }
        switch review.request.route {
        case .grant: await connectReviewed(review)
        case .vendor: await importReviewed(review)
        default: return
        }
    }

    /// Builds the grant connect from the reviewed bytes; an unchanged retry of an unsettled one keeps its key.
    private func connectReviewed(_ review: SourceReview) async {
        let request = review.request
        pendingSentDomains = request.sent
        if let pending = grantConnect, pending.grantID == request.sourceID, pending.owner == review.owner,
           pending.identity == review.identity, pending.origin == review.origin, pending.request.body == request.body {
            await sendGrantConnect()
            return
        }
        grantConnect = GrantConnectIntent(grantID: request.sourceID, owner: review.owner, origin: review.origin, identity: review.identity,
                                          request: MailboxImportIntent(path: request.path, owner: review.owner, body: request.body, key: UUID().uuidString))
        await sendGrantConnect()
    }

    /// Sends the confirmed connect, unchanged, for the member, workspace and grant it was confirmed in.
    private func sendGrantConnect() async {
        guard let intent = grantConnect, !busy else { return }
        // Checked again before every send, including the one after a fresh sign-in.
        let identity = await env.api.identity
        guard grantConnect == intent, !busy else { return }
        guard env.session.user?.id == intent.owner.userID, env.session.currentOrgID == intent.owner.orgID,
              grant?.id == intent.grantID, env.session.canAct(.manageEmails),
              APIClient.originKey() == intent.origin, identity == intent.identity else {
            grantConnect = nil
            showError(RequestScopeError.workspaceChanged.localizedDescription)
            return
        }
        busy = true
        defer { busy = false }
        do {
            // The shared import intent carries the same bytes and key, and refuses a key past its lifetime.
            let started = try await intent.request.send(env.api)
            guard grantConnect?.request.key == intent.request.key else { return }
            grantConnect = nil
            picked = []
            sentDomains = pendingSentDomains
            startedImport(started, scope: .init(owner: intent.owner, origin: intent.origin, identity: intent.identity))
            if let note = await grantDefaults.remember(env) { showError(note) }
        } catch let error as APIError where error.code == "reauth_required" {
            // Refused before it ran; after the sign-in the same request goes again.
            showReauth = true
        } catch is CancellationError {
            return
        } catch {
            if MailboxImportIntent.outcomeLost(error) {
                // Asking again can't settle it, so only a new review and confirmation starts another.
                if grantConnect?.request.key == intent.request.key { grantConnect = nil }
                showError(MailboxImportIntent.Lost().localizedDescription)
            } else if MailboxImportIntent.unsettled(error) {
                // It may have started: the same request under the same key settles it rather than starting another.
                showError("Warmbly couldn't confirm the connect started. Check the mailbox list or Imports before trying again; trying again unchanged won't connect anything twice.")
            } else {
                if grantConnect?.request.key == intent.request.key { grantConnect = nil }
                showError(error)
            }
        }
    }

    private func openVendorKey(_ entry: VendorCatalogEntry, updating: VendorConnection?) {
        vendorEntry = entry
        vendorConnection = updating
        vendorLabel = ""
        vendorValues = [:]
        vendorViaKey = true
        goTo(.vendorKey)
        if let first = entry.fields.first(where: \.required) { focusSoon(.vendorField(first.key)) }
    }

    private func openVendorConnection(_ conn: VendorConnection) {
        if vendorConnection?.id != conn.id {
            vendorMailboxes = nil
            resetPick()
        }
        vendorConnection = conn
        vendorEntry = (catalog ?? []).first { $0.id == conn.vendor }
        vendorViaKey = false
        goTo(.vendorMailboxes)
        if vendorMailboxes == nil { Task { await loadVendorMailboxes() } }
    }

    private func saveVendorKey() async {
        guard let entry = vendorEntry, !busy else { return }
        focused = nil
        busy = true
        defer { busy = false }
        var fields: [String: String] = [:]
        for field in entry.fields {
            let value = (vendorValues[field.key] ?? "").trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { fields[field.key] = value }
        }
        do {
            let conn: VendorConnection
            if let existing = vendorConnection {
                conn = try await env.api.patch("emails/vendors/\(existing.id)", body: UpdateVendorBody(fields: fields))
            } else {
                let label = vendorLabel.trimmingCharacters(in: .whitespaces)
                conn = try await env.api.post("emails/vendors", body: CreateVendorBody(vendor: entry.id, label: label, fields: fields))
            }
            vendorConnections = [conn] + vendorConnections.filter { $0.id != conn.id }
            vendorConnection = conn
            vendorMailboxes = nil
            resetPick()
            goTo(.vendorMailboxes)
            await loadVendorMailboxes()
        } catch let error as APIError where error.code == "mailbox_vendor_rate_limited" {
            showError("\(entry.label) is limiting requests right now. Wait a minute and try again.")
        } catch {
            showError(error)
        }
    }

    private func loadVendorMailboxes() async {
        guard let conn = vendorConnection, let owner = currentOwner else { return }
        listError = nil
        do {
            let list: DataList<VendorMailbox> = try await env.api.get("emails/vendors/\(conn.id)/mailboxes")
            // A switch, another member or another account since the request started owns the screen now.
            guard currentOwner == owner, route == .vendor, vendorConnection?.id == conn.id else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                vendorMailboxes = list.data
                let choosable = Set(list.data.filter { PickItem($0, showWorkspace: false).selectable }.map(\.id))
                picked.formIntersection(choosable)
            }
        } catch is CancellationError {
            return
        } catch {
            guard currentOwner == owner, route == .vendor, vendorConnection?.id == conn.id else { return }
            listError = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Sends the reviewed vendor import's bytes for the member and workspace that confirmed them; an unchanged retry keeps its key.
    private func importReviewed(_ review: SourceReview) async {
        let request = review.request
        let ids = Set(picked)
        let settings = request.warmup
        let domains = request.sent
        let intent: MailboxImportIntent
        if let pending = vendorImport, pending.path == request.path, pending.owner == review.owner, pending.body == request.body {
            intent = pending
        } else {
            intent = MailboxImportIntent(path: request.path, owner: review.owner, body: request.body, key: UUID().uuidString)
        }
        vendorImport = intent
        busy = true
        defer { busy = false }
        do {
            let started = try await intent.send(env.api)
            guard vendorImport?.key == intent.key else { return }
            vendorImport = nil
            picked.subtract(ids)
            sentDomains = domains
            startedImport(started, scope: .init(owner: review.owner, origin: review.origin, identity: review.identity))
            if let note = await importDefaults.remember(env, sent: settings) { showError(note) }
        } catch is CancellationError {
            return
        } catch {
            if MailboxImportIntent.outcomeLost(error) {
                if vendorImport?.key == intent.key { vendorImport = nil }
                showError(MailboxImportIntent.Lost().localizedDescription)
            } else if MailboxImportIntent.unsettled(error) {
                showError(MailboxImportIntent.Unsettled().localizedDescription)
            } else {
                if vendorImport?.key == intent.key { vendorImport = nil }
                showError(error)
            }
        }
    }

    // MARK: - Linking a vendor workspace

    /// An approval closed with no trusted return, held only until the member answers.
    struct UnconfirmedLink: Identifiable, Equatable {
        let link: GraphKitLink.Link
        let approval: GraphKitLink.Approval
        var id: String { link.sessionID }
    }

    /// Opens the confirmation with the setting the link will actually land with. With no account it links a new one; agency accounts are never relinked here.
    private func presentLink(_ entry: VendorCatalogEntry, relinking: VendorConnection? = nil) {
        let target = relinking.flatMap { $0.isLinked && $0.agencyConnectionID == nil ? $0 : nil }
        linkRelinking = target
        linkAutoAdd = target.map { $0.autoAdd ?? false } ?? true
        confirmingLink = entry
    }

    private func linkVendor(autoAdd: Bool, current: Bool?, relinking: VendorConnection?) async {
        guard !linking else { return }
        errorMessage = nil
        linking = true
        defer { linking = false }
        do {
            let approval = try await GraphKitLink.start(env, autoAdd: autoAdd, current: current, relinking: relinking)
            switch try await GraphKitLink.approve(approval) {
            case let .returned(link):
                await finishLink(link, approval)
            case let .closed(link):
                unconfirmedLink = UnconfirmedLink(link: link, approval: approval)
            }
        } catch GraphKitLink.Failure.cancelled {
            return
        } catch {
            showError(error)
        }
    }

    /// Records the linked workspace, applies the auto-add choice, and opens its mailboxes.
    private func finishLink(_ link: GraphKitLink.Link, _ approval: GraphKitLink.Approval) async {
        linking = true
        defer { linking = false }
        do {
            var conn = try await GraphKitLink.complete(link, for: approval, env: env)
            do {
                conn = try await GraphKitLink.applyAutoAdd(to: conn, for: approval, env: env)
                if let note = GraphKitLink.autoAddNote(conn, for: approval) { showError(note) }
            } catch GraphKitLink.Failure.workspaceChanged {
                return
            } catch {
                // The link stands; the vendor account it opens shows the real setting and can change it.
                showError(GraphKitLink.autoAddFailure(approval.autoAdd, actual: conn.autoAdd, error: error) + " Change it on the vendor account.")
            }
            guard await GraphKitLink.isBound(approval, env) else { return }
            vendorConnections = [conn] + vendorConnections.filter { $0.id != conn.id }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            openVendorConnection(conn)
        } catch GraphKitLink.Failure.workspaceChanged {
            // Started in another workspace or sign-in; nothing of it lands on this screen.
            return
        } catch let error as APIError where error.code == "mailbox_vendor_graphkit_not_linked" {
            showError("GraphKit hasn't linked that workspace, so nothing was added. Link it again and approve Warmbly.")
        } catch {
            showError(error)
        }
    }

    private func readFile(_ result: Result<URL, Error>) {
        guard case let .success(url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // The server takes up to 10 MB; a larger file is refused before any of it is read.
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= Self.importMaxBytes else {
            showError("That file is larger than 10 MB. Split it, or export only the mailbox columns.")
            return
        }
        guard let data = try? Data(contentsOf: url), data.count <= Self.importMaxBytes else {
            showError("That file couldn't be read, or is larger than 10 MB.")
            return
        }
        let ext = url.pathExtension.lowercased()
        let mime = ext == "xlsx"
            ? "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            : (ext == "csv" ? "text/csv" : "text/plain")
        withAnimation(.snappy) {
            fileDraft.setFile(APIClient.UploadFile(field: "file", filename: url.lastPathComponent, mimeType: mime, data: data))
            errorMessage = nil
        }
    }

    /// Who a file import belongs to; a change here drops the file, the list and the shared password.
    private var fileOwnerKey: String {
        "\(env.session.user?.id ?? "")|\(env.session.currentOrgID ?? "")|\(env.session.canAct(.manageEmails))|\(APIClient.originKey())"
    }

    private var currentOwner: WorkspaceOwner? {
        guard let user = env.session.user?.id, let org = env.session.currentOrgID else { return nil }
        return WorkspaceOwner(userID: user, orgID: org)
    }

    /// Binds the draft to the member, workspace, access, server and sign-in now; returns false when it dropped one.
    private func bindFileDraft() async -> Bool {
        let identity = await env.api.identity
        let dropped = fileDraft.bind(currentOwner, canImport: env.session.canAct(.manageEmails), origin: APIClient.originKey(), identity: identity)
        guard dropped else { return true }
        fileReview = nil
        guard route == .file, page == .fileSource || page == .fileReview else { return false }
        editingColumns = false
        confirmingFileImport = false
        confirmingUnknownRetry = false
        focused = nil
        direction = -1
        withAnimation(Self.push) {
            route = .undecided
            page = .provider
            scroll.scrollTo(edge: .top)
        }
        showError("Your workspace or access changed, so the list was cleared.")
        return false
    }

    /// Reads the list for the review, unless the review already answers these inputs.
    private func previewFileImport() async {
        if fileDraft.isFresh {
            goTo(.fileReview)
            return
        }
        focused = nil
        busy = true
        defer { busy = false }
        await fileDraft.runPreview(env.api, owner: currentOwner)
        if let error = fileDraft.previewError {
            showError(error)
        } else if fileDraft.preview != nil {
            showAllDomains = false
            goTo(.fileReview)
        }
    }

    /// Re-reads the list after a column, header or shared password change, once typing settles.
    private func refreshFilePreview() async {
        guard page == .fileReview, fileDraft.hasInput, !fileDraft.isFresh, !fileDraft.sending else { return }
        if fileDraft.preview != nil {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
        }
        await fileDraft.runPreview(env.api, owner: currentOwner)
    }

    /// The file import the screen would start now, with its domain choices, or why it can't start.
    private func fileSubmission(_ owner: WorkspaceOwner) throws -> (MailboxFileImportDraft.Submission, MailboxImportDomainChoices, Int) {
        guard env.session.canAct(.manageEmails), owner == fileDraft.owner else { throw WorkspaceIssue("You can't import mailboxes in this workspace.") }
        if !fileDraft.emailColumnRisky, let issue = fileDomains.issue { throw WorkspaceIssue(issue) }
        // Domain choices travel only for exactly the reviewed preview; a risky email column carries none.
        guard let reviewed = reviewedFileDomains else { throw WorkspaceIssue("The list changed since you reviewed it. Check it again before importing.") }
        fileDraft.domainChoices = reviewed
        guard importDefaults.settings.issue == nil, fileDraft.blocker == nil,
              let submission = fileDraft.submission(owner: owner, warmup: importDefaults.settings.sendable) else {
            throw WorkspaceIssue("The list changed since you reviewed it. Check it again before importing.")
        }
        return (submission, reviewed, fileDraft.emailColumnRisky ? 0 : fileDomains.dnsFollowUps)
    }

    /// Freezes what the file confirmation shows, for this preview, member, workspace, server and sign-in.
    private func reviewFileImport() async {
        guard !busy, !fileDraft.sending, let owner = currentOwner else { return }
        guard await bindFileDraft() else { return }
        let identity = await env.api.identity
        guard currentOwner == owner, page == .fileReview, fileDraft.scope?.identity == identity else { return }
        do {
            let (submission, choices, dnsLeft) = try fileSubmission(owner)
            fileReview = FileReview(key: submission.key, fields: submission.fields, choices: choices, dnsLeft: dnsLeft, owner: owner,
                                    origin: APIClient.originKey(), identity: identity, summary: fileImportSummary)
            confirmingFileImport = true
        } catch {
            showError(error)
        }
    }

    /// Starts exactly the reviewed import, once. A lost answer is never sent again on its own.
    private func startFileImport(_ review: FileReview) async {
        guard !busy, !fileDraft.sending else { return }
        _ = await bindFileDraft()
        let identity = await env.api.identity
        guard let owner = currentOwner, owner == review.owner, APIClient.originKey() == review.origin, identity == review.identity,
              fileDraft.scope == .init(owner: review.owner, origin: review.origin, identity: review.identity) else {
            fileReview = nil
            showError("Your sign-in, server or workspace changed since you reviewed this, so nothing was sent. Review it again here.")
            return
        }
        let submission: MailboxFileImportDraft.Submission
        do {
            let built = try fileSubmission(owner)
            submission = built.0
            // The preview, columns, password, choices or settings changed after the confirmation was shown.
            guard submission.key == review.key, submission.fields == review.fields, built.1 == review.choices,
                  submission.origin == review.origin, submission.identity == review.identity else {
                fileReview = nil
                showError("The list or its choices changed since you reviewed them, so nothing was sent. Review and confirm again.")
                return
            }
        } catch {
            showError(error)
            return
        }
        let reviewed = review.choices
        let fileDNSLeft = review.dnsLeft
        focused = nil
        busy = true
        defer { busy = false }
        do {
            let started = try await fileDraft.send(submission, api: env.api)
            let scope = MailboxFileImportDraft.Scope(owner: submission.owner, origin: submission.origin, identity: submission.identity)
            guard fileDraft.scope == scope, currentOwner == submission.owner else { return }
            sentDomains = SentDomains(choices: reviewed, dnsLeft: fileDNSLeft)
            fileReview = nil
            fileDraft.discard()
            fileDomains.reset()
            fileDomainsKey = nil
            startedImport(started, scope: scope)
            if let note = await importDefaults.remember(env, sent: submission.warmup) { showError(note) }
        } catch {
            guard currentOwner == submission.owner else { return }
            if fileDraft.outcomeUnknown {
                // The review it answered is spent; a second start needs the member's explicit choice.
                fileReview = nil
                showError("Warmbly couldn't confirm the import started. Check Imports before starting it again.")
            } else {
                showError(error)
            }
        }
    }

    /// Follows a running import. A refusal or repeated failure stops and says so instead of polling on.
    private func pollJob() async {
        guard let id = job?.id, id != "debug" else { return }
        guard let scope = jobScope else { return }
        pollProblem = nil
        var failures = 0
        while !Task.isCancelled, job?.isRunning == true {
            try? await Task.sleep(for: .seconds(failures == 0 ? 2.5 : min(30, 2.5 * Double(1 << failures))))
            guard !Task.isCancelled, job?.id == id, jobScope == scope else { return }
            guard await jobScopeHolds(scope) else {
                dropForeignJob()
                return
            }
            let api = env.api
            do {
                let fresh: MailboxImportJob = try await WorkspaceContext.$identity.withValue(scope.identity) {
                    try await WorkspaceContext.$origin.withValue(scope.origin) {
                        try await WorkspaceContext.$owner.withValue(scope.owner) {
                            try await api.get("emails/imports/\(id)")
                        }
                    }
                }
                guard job?.id == id, jobScope == scope else { return }
                guard await jobScopeHolds(scope) else {
                    if job?.id == id, jobScope == scope { dropForeignJob() }
                    return
                }
                guard job?.id == id, jobScope == scope else { return }
                // Only the job this page follows; any other answer is not this import's progress.
                guard fresh.id == id else {
                    failures += 1
                    if failures >= 5 {
                        pollProblem = "Warmbly couldn't check on the import. It keeps running on the server; check again or open Imports."
                        return
                    }
                    continue
                }
                failures = 0
                withAnimation(.snappy) { job = fresh }
                if !fresh.isRunning {
                    onImported?()
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                if error is RequestScopeError {
                    if job?.id == id, jobScope == scope { dropForeignJob() }
                    return
                }
                if let problem = Self.pollRefusal(error) {
                    pollProblem = problem
                    return
                }
                failures += 1
                if failures >= 5 {
                    pollProblem = "Warmbly couldn't check on the import. It keeps running on the server; check again or open Imports."
                    return
                }
            }
        }
    }

    /// The member, workspace, server and sign-in that started the job are still the current ones.
    private func jobScopeHolds(_ scope: MailboxFileImportDraft.Scope) async -> Bool {
        let identity = await env.api.identity
        return currentOwner == scope.owner && APIClient.originKey() == scope.origin && identity == scope.identity
    }

    /// A definite refusal ends polling; anything else is retried with a growing pause.
    private static func pollRefusal(_ error: Error) -> String? {
        guard let error = error as? APIError else { return nil }
        switch error {
        case .unauthorized:
            return "Your session ended, so the import's progress can't be shown. It keeps running on the server."
        case let .server(status, _) where status == 403:
            return "You no longer have access to this import. It keeps running on the server."
        case let .server(status, _) where status == 404:
            return "This import isn't in the current workspace."
        default:
            return nil
        }
    }

    private func submitAppPassword() async {
        focused = nil
        busy = true
        defer { busy = false }
        let address = trimmedEmail
        let gmail = KnownHost.gmail
        let body = MailboxSMTPConnectBody(
            email: address,
            name: trimmedName,
            smtp: MailboxServerCredentials(username: address, password: cleanedAppPassword, host: gmail.smtpHost, port: gmail.smtpPort, security: "starttls"),
            imap: MailboxServerCredentials(username: address, password: cleanedAppPassword, host: gmail.imapHost, port: 993, security: "tls")
        )
        do {
            let account: EmailAccount = try await env.api.post("emails/onboarding/smtp-imap", body: body)
            finishConnect(account)
        } catch {
            showError(error)
        }
    }

    private func submitSMTP() async {
        focused = nil
        busy = true
        defer { busy = false }
        let imapPortValue = Int(imapPort) ?? 993
        let smtpPortValue = Int(smtpPort) ?? 587
        let body = MailboxSMTPConnectBody(
            email: trimmedEmail,
            name: trimmedName,
            smtp: MailboxServerCredentials(
                username: sameLogin ? imapUsername : smtpUsername,
                password: sameLogin ? imapPassword : smtpPassword,
                host: smtpHost.trimmingCharacters(in: .whitespaces),
                port: smtpPortValue,
                security: Self.security(forPort: smtpPortValue)
            ),
            imap: MailboxServerCredentials(
                username: imapUsername,
                password: imapPassword,
                host: imapHost.trimmingCharacters(in: .whitespaces),
                port: imapPortValue,
                security: Self.security(forPort: imapPortValue)
            )
        )
        do {
            let account: EmailAccount = try await env.api.post("emails/onboarding/smtp-imap", body: body)
            finishConnect(account)
        } catch {
            showError(error)
        }
    }

    private func startWarmup() async {
        guard let account = connectedAccount, warmupOffer == .offer else { return }
        withAnimation(.easeOut(duration: 0.2)) { warmupOffer = .starting }
        do {
            let updated: EmailAccount = try await env.api.post("emails/\(account.id)/warmup/start")
            connectedAccount = updated
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { warmupOffer = .active }
        } catch {
            let message = (error as? APIError)?.errorDescription ?? error.localizedDescription
            withAnimation(.easeOut(duration: 0.2)) { warmupOffer = .failed(message) }
            errorPulse += 1
        }
    }

    // MARK: - Debug

    #if DEBUG
    /// WARMBLY_DEBUG_CONNECT opens a step, with sample data where it needs a server.
    private func applyDebugLaunch() -> Bool {
        guard let target = ProcessInfo.processInfo.environment["WARMBLY_DEBUG_CONNECT"], target != "provider" else { return false }
        name = "Alex Rivera"
        email = "alex@sunriselabs.io"
        let sample = MailboxGrant(id: "debug", provider: .google, tenant: "sunriselabs.io", adminEmail: "it@sunriselabs.io", domains: ["sunriselabs.io"], status: "active", lastError: nil, mailboxes: 3)
        let apiKey = VendorField(key: "api_key", label: "API key", secret: true, required: true, help: "Settings, then API, in your vendor's dashboard.")
        let vendors = [
            ("inboxkit", "InboxKit"), ("zapmail", "Zapmail"), ("mailforge", "Mailforge"),
            ("infraforge", "Infraforge"), ("maildoso", "Maildoso"), ("scaledmail", "ScaledMail"),
        ].map { VendorCatalogEntry(id: $0.0, label: $0.1, website: nil, keyHelpURL: "https://example.com", fields: [apiKey]) }
        let zapmail = VendorConnection(id: "c1", vendor: "zapmail", label: "Zapmail", status: "active", lastError: nil, mailboxes: 12)
        grantConfig = MailboxGrantConfig(googleEnabled: true, microsoftEnabled: true, googleMissing: nil, microsoftMissing: nil)
        grants = [sample]
        catalog = vendors
        sourcesLoaded = true
        switch target {
        case "home": break
        case "google": page = .google
        case "twostep": route = .appPassword; page = .twoStep
        case "apppassword": route = .appPassword; page = .createPassword
        case "appconnect": route = .appPassword; page = .appConnect; email = "alex@gmail.com"
        case "account": route = .other; email = "alex@zoho.com"; page = .account
        case "imap": route = .other; email = "alex@zoho.com"; fillKnownHost(); page = .imap
        case "smtp": route = .other; email = "alex@zoho.com"; fillKnownHost(); page = .smtp
        case "grants": route = .grant; page = .grants
        case "vendors":
            vendorConnections = [zapmail]
            route = .vendor; page = .vendors
        case "vendorkey":
            vendorEntry = vendors[0]; vendorViaKey = true; route = .vendor; page = .vendorKey
        case "vendormailboxes":
            vendorEntry = vendors[1]
            vendorConnection = zapmail
            vendorMailboxes = [
                VendorMailbox(id: "1", email: "alex@outreach-acme.io", name: "Alex Rivera", provider: "google", status: "active", workspace: nil, connected: true),
                VendorMailbox(id: "2", email: "maya@outreach-acme.io", name: "Maya Chen", provider: "google", status: "active", workspace: nil, connected: false),
                VendorMailbox(id: "3", email: "sam@getacme.co", name: "Sam Okafor", provider: "microsoft", status: "active", workspace: nil, connected: false),
                VendorMailbox(id: "4", email: "lena@getacme.co", name: "Lena Fischer", provider: "google", status: "suspended", workspace: nil, connected: false),
            ]
            picked = ["2"]
            route = .vendor; page = .vendorMailboxes
        case "file": route = .file; page = .fileSource
        case "filereview":
            route = .file
            fileDraft.debugLoad("alex@acme.io, pass", preview: MailboxImportPreview(
                format: "csv", hasHeader: true, vendor: .init(id: "zapmail", label: "Zapmail"),
                mapping: ["0": "email", "1": "app_password"],
                summary: .init(total: 14, ready: 11, needsSignin: 2, invalid: 1, existing: 0, duplicate: 0),
                domains: [
                    .init(domain: "outreach-acme.io", mailHost: "google_workspace", label: "Google Workspace", rows: 9, passwordAuth: "app_password", appPasswordURL: "https://myaccount.google.com/apppasswords"),
                    .init(domain: "getacme.co", mailHost: "microsoft365", label: "Microsoft 365", rows: 2, passwordAuth: "oauth_only", appPasswordURL: nil),
                    .init(domain: "acme-mail.com", mailHost: "zoho", label: "Zoho Mail", rows: 3, passwordAuth: "app_password", appPasswordURL: "https://accounts.zoho.com"),
                ],
                issues: [.init(cause: "bad_email", title: "Not an email address", fix: "Row 7 has no valid address in the email column.", count: 1)]
            ))
            page = .fileReview
        case "users", "running":
            route = .grant
            grant = sample
            users = [
                GrantDirectoryUser(id: "1", email: "alex@sunriselabs.io", name: "Alex Rivera", enabled: true, connected: true, upgrade: nil),
                GrantDirectoryUser(id: "2", email: "maya@sunriselabs.io", name: "Maya Chen", enabled: true, connected: false, upgrade: nil),
                GrantDirectoryUser(id: "3", email: "sam@sunriselabs.io", name: "Sam Okafor", enabled: true, connected: false, upgrade: true),
                GrantDirectoryUser(id: "4", email: "lena@sunriselabs.io", name: "Lena Fischer", enabled: true, connected: false, upgrade: nil),
                GrantDirectoryUser(id: "5", email: "old@sunriselabs.io", name: "Former Intern", enabled: false, connected: false, upgrade: nil),
            ]
            picked = ["2", "4"]
            if target == "running" {
                job = MailboxImportJob(id: "debug", status: "running", total: 2, counts: ["connected": 1], causes: nil)
                page = .running
            } else {
                page = .users
            }
        default: return false
        }
        return true
    }
    #endif
}

/// Rows and cards rise in one after another when a step opens.
private struct StaggerIn: ViewModifier {
    let index: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 14)
            .onAppear {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.84).delay(0.06 + Double(min(index, 8)) * 0.045)) {
                    shown = true
                }
            }
    }
}

private extension View {
    func staggerIn(_ index: Int) -> some View { modifier(StaggerIn(index: index)) }
}

/// A square that ticks when its row is picked.
private struct PickSquare: View {
    let on: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(WTheme.hairlineStrong, lineWidth: 1.5)
                .opacity(on ? 0 : 1)
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(WTheme.ink)
                .scaleEffect(on ? 1 : 0.4)
                .opacity(on ? 1 : 0)
            Image(systemName: "checkmark")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(WTheme.inkInverse)
                .scaleEffect(on ? 1 : 0.3)
                .opacity(on ? 1 : 0)
        }
        .frame(width: 22, height: 22)
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: on)
    }
}

/// The well-known hosts whose servers the app fills in from the address.
/// Mirrors the backend's `mailhost` table for consumer domains.
private struct KnownHost: Equatable {
    var label: String
    var mark: MailboxBrand.Mark
    var smtpHost: String
    var smtpPort: Int
    var imapHost: String
    var appPasswordURL: String?
    /// Why this flow cannot connect the address, when it can't.
    var refusal: String?
    /// The provider sign-in that connects the address instead.
    var oauth: MailboxOAuthProvider? = nil

    static let gmail = KnownHost(
        label: "Gmail", mark: .google, smtpHost: "smtp.gmail.com", smtpPort: 587, imapHost: "imap.gmail.com",
        appPasswordURL: "https://myaccount.google.com/apppasswords"
    )

    static func forEmail(_ email: String) -> KnownHost? {
        guard let at = email.lastIndex(of: "@") else { return nil }
        let domain = email[email.index(after: at)...].lowercased()
        guard domain.contains(".") else { return nil }
        let first = domain.split(separator: ".").first.map(String.init) ?? ""
        let tld = domain.split(separator: ".").last.map(String.init) ?? "com"

        switch domain {
        case "gmail.com", "googlemail.com":
            return gmail
        case "aol.com":
            return KnownHost(label: "AOL Mail", mark: .asset("Host-aol"), smtpHost: "smtp.aol.com", smtpPort: 465, imapHost: "imap.aol.com", appPasswordURL: "https://login.aol.com/account/security")
        case "icloud.com", "me.com", "mac.com":
            return KnownHost(label: "iCloud Mail", mark: .asset("Host-icloud"), smtpHost: "smtp.mail.me.com", smtpPort: 587, imapHost: "imap.mail.me.com", appPasswordURL: "https://account.apple.com/account/manage")
        case "fastmail.com", "fastmail.fm":
            return KnownHost(label: "Fastmail", mark: .asset("Host-fastmail"), smtpHost: "smtp.fastmail.com", smtpPort: 465, imapHost: "imap.fastmail.com", appPasswordURL: "https://app.fastmail.com/settings/security/apps")
        case "proton.me", "protonmail.com", "pm.me":
            return KnownHost(label: "Proton Mail", mark: .asset("Host-proton"), smtpHost: "", smtpPort: 0, imapHost: "",
                             refusal: "Proton Mail only works through Proton Bridge on a computer, so it can't connect here.")
        default:
            break
        }
        switch first {
        case "yahoo", "ymail", "rocketmail":
            return KnownHost(label: "Yahoo Mail", mark: .asset("Host-yahoo"), smtpHost: "smtp.mail.yahoo.com", smtpPort: 465, imapHost: "imap.mail.yahoo.com", appPasswordURL: "https://login.yahoo.com/account/security")
        case "zoho", "zohomail":
            let zone = "zoho." + domain.split(separator: ".").dropFirst().joined(separator: ".")
            return KnownHost(label: "Zoho Mail", mark: .asset("Host-zoho"), smtpHost: "smtp.\(zone)", smtpPort: 465, imapHost: "imap.\(zone)", appPasswordURL: "https://accounts.\(zone)/home#security/app_password")
        case "yandex":
            return KnownHost(label: "Yandex Mail", mark: .asset("Host-yandex"), smtpHost: "smtp.yandex.com", smtpPort: 465, imapHost: "imap.yandex.com", appPasswordURL: "https://id.yandex.com/security/app-passwords")
        case "gmx":
            return KnownHost(label: "GMX", mark: .asset("Host-gmx"), smtpHost: "mail.gmx.\(tld)", smtpPort: 587, imapHost: "imap.gmx.\(tld)")
        case "outlook", "hotmail", "live", "msn":
            return KnownHost(label: "Outlook.com", mark: .microsoft, smtpHost: "", smtpPort: 0, imapHost: "",
                             refusal: "Outlook.com connects with Microsoft sign-in, not a password.", oauth: .outlook)
        default:
            return nil
        }
    }
}

private extension View {
    /// Flat hairline card used across the connect flow.
    func connectCard(radius: CGFloat = 18) -> some View {
        background(WTheme.raised, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
            )
    }
}

/// `POST /emails/grants/:id/connect` with the full import settings the server accepts.
private struct GrantImportRequest: Encodable {
    var userIDs: [String]
    var options: MailboxFileImportOptions

    enum CodingKeys: String, CodingKey {
        case userIDs = "user_ids"
        case options
    }
}

/// A confirmed grant connect: who confirmed it where and under which sign-in, for which grant, and its exact bytes and key.
private struct GrantConnectIntent: Equatable {
    let grantID: String
    let owner: WorkspaceOwner
    let origin: String
    let identity: Int
    /// Kept across retries and sign-ins, so every resend shares one first-dispatch clock.
    let request: MailboxImportIntent
}

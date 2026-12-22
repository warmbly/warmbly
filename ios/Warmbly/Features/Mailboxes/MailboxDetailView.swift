import SwiftUI

enum MailboxDetailTab: String, CaseIterable, Identifiable {
    case overview, warmup, sending, setup

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .warmup: return "Warmup"
        case .sending: return "Sending"
        case .setup: return "Settings"
        }
    }

    var icon: String {
        switch self {
        case .overview: return "waveform.path.ecg"
        case .warmup: return "flame.fill"
        case .sending: return "paperplane.fill"
        case .setup: return "gearshape.fill"
        }
    }
}

/// Mailbox detail: canvas header with health/usage/warmup tiles, swipeable tabs for
/// Overview / Warmup / Setup. Pushed onto the Accounts tab stack, so it does
/// NOT create its own NavigationStack. Claims presence on `mailbox:<id>` and
/// reloads on the emailAccounts/analytics pulse.
struct MailboxDetailView: View {
    private enum SetupField: Hashable { case name, replyTo }
    /// A start or resume and the state it was chosen from.
    struct PendingWarmupStart {
        let verb: String
        let fromOff: Bool
        let review: MailboxWarmupLifecycleReview
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeDetail) private var closeDetail

    @State private var store: MailboxDetailStore
    @State private var tab: MailboxDetailTab = .overview
    @State private var displayName = ""
    @State private var replyTo = ""
    @State private var fieldsSeeded = false
    @State private var confirmDisconnect = false
    /// What the disconnect confirmation described, rechecked before the request goes out.
    @State private var disconnectReviewed: MailboxCloudDisconnect?
    @State private var checkingDisconnect = false
    @State private var checkingCloud = false
    /// The warmup state Stop was chosen from; rechecked before it is sent.
    @State private var stopReview: MailboxWarmupLifecycleReview?
    /// A start or resume waiting for the member to authorize what it does.
    @State private var pendingStart: PendingWarmupStart?
    @State private var showTagPicker = false
    @State private var showReconnect = false
    /// One action for every write here: a fresh sign-in retries it, a workspace switch drops it.
    @State private var action = WorkspaceAction()
    /// The workspace this mailbox was opened in; the screen leaves when it changes.
    @State private var openedInOrg: String?
    /// Whether the server is self-hosted, which decides if it has a Warmbly Cloud link to read.
    @State private var selfHosted: Bool?
    /// Advisor recommendations about this mailbox, read beside the page.
    @State private var advisor = AdvisorEntityFindings()
    @FocusState private var focusedField: SetupField?

    init(account: EmailAccount, initialTab: MailboxDetailTab = .overview) {
        _store = State(initialValue: MailboxDetailStore(account: account))
        _tab = State(initialValue: initialTab)
    }

    private var account: EmailAccount { store.account }
    private var health: MailboxHealth? { store.analytics?.health }
    /// Writes need manage-emails as an action; a restricted member never holds it in scope.
    private var canManage: Bool { env.session.canAct(.manageEmails) }

    var body: some View {
        withDisconnectAndTags
    }

    private var scaffold: some View {
        AirDetailScaffold(
            tabs: MailboxDetailTab.allCases.map { AirTabItem(id: $0.rawValue, title: $0.title, icon: $0.icon) },
            selection: Binding(
                get: { tab.rawValue },
                set: { tab = MailboxDetailTab(rawValue: $0) ?? .overview }
            )
        ) {
            hero
        } content: {
            content
        }
    }

    private var withLoadEffects: some View {
        scaffold
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .presenceResource(store.presenceKey)
            .task {
                seedFieldsIfNeeded()
                if openedInOrg == nil { openedInOrg = env.session.currentOrgID }
                await bindAccess()
                await store.loadAll(env.api, canManage: canManage)
            }
            .onChange(of: env.realtime.pulse(for: .emailAccounts)) {
                Task {
                    await store.loadAccount(env.api)
                    await store.loadAnalytics(env.api)
                    await store.loadSync(env.api)
                    await store.loadBanStatus(env.api)
                    await store.loadCloud(env.api)
                }
            }
            .onChange(of: env.realtime.pulse(for: .analytics)) {
                Task {
                    await store.loadAnalytics(env.api)
                    await store.loadHistory(env.api)
                }
            }
            // A role change while it is open: reads follow what the member may see now.
            .onChange(of: accessKey) { _, _ in
                Task {
                    await bindAccess()
                    await store.loadAll(env.api, canManage: canManage)
                }
            }
            .onDisappear { store.flushPendingEdits(env.api) }
    }

    private var withScopeEffects: some View {
        withLoadEffects
            // A mailbox belongs to one workspace; after a switch it is not this screen's to show.
            .onChange(of: env.session.currentOrgID) { _, current in
                if let openedInOrg, current != openedInOrg { leave() }
            }
            .onChange(of: store.isGone) { _, gone in
                if gone { leave() }
            }
            .onChange(of: account.name) { _, name in
                if focusedField != .name { displayName = name ?? "" }
            }
            .onChange(of: account.replyTo) { _, value in
                if focusedField != .replyTo { replyTo = value ?? "" }
            }
            .workspaceAction(action)
    }

    private var withWarmupDialogs: some View {
        withScopeEffects
            .sheet(isPresented: $showReconnect) {
                MailboxReconnectSheet(account: account) { reconnected in
                    store.apply(reconnected)
                    Task { await store.loadAll(env.api, canManage: canManage) }
                }
            }
            .confirmationDialog(
                MailboxWarmupCopy.stopTitle,
                isPresented: Binding(get: { stopReview != nil }, set: { if !$0 { stopReview = nil } }),
                titleVisibility: .visible,
                presenting: stopReview
            ) { reviewed in
                Button("Stop warmup", role: .destructive) {
                    lifecycle("stop", reviewed: reviewed)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(MailboxWarmupCopy.stopConsent)
            }
            .confirmationDialog(
                pendingStart?.verb == "start" ? "Start warmup?" : "Resume warmup?",
                isPresented: Binding(get: { pendingStart != nil }, set: { if !$0 { pendingStart = nil } }),
                titleVisibility: .visible,
                presenting: pendingStart
            ) { pending in
                Button(pending.verb == "start" ? "Start warmup" : "Resume warmup") {
                    lifecycle(pending.verb, reviewed: pending.review)
                }
                Button("Cancel", role: .cancel) {}
            } message: { pending in
                Text(MailboxWarmupCopy.startConsent(fromOff: pending.fromOff))
            }
            .onChange(of: focusedField) { previous, current in
                // Text rows save on focus loss, like the profile settings rows.
                if previous == .name, current != .name { saveDisplayName() }
                if previous == .replyTo, current != .replyTo { saveReplyTo() }
            }
    }

    private var withDisconnectAndTags: some View {
        withWarmupDialogs
            .confirmationDialog(
                "Disconnect \(account.email)?",
                isPresented: $confirmDisconnect,
                titleVisibility: .visible
            ) {
                Button("Disconnect", role: .destructive) {
                    guard let reviewed = disconnectReviewed else { return }
                    action.run({
                        // Checked again, also after a fresh sign-in, so the effect is the one approved.
                        try await requireDisconnect(reviewed)
                        try await store.deleteAccount(env.api)
                        leave()
                    }, in: env.session.currentOrgID)
                }
                Button("Cancel", role: .cancel) { disconnectReviewed = nil }
            } message: {
                Text(disconnectMessage)
            }
            .sheet(isPresented: $showTagPicker) {
                MailboxTagPickerSheet(
                    title: "Mailbox tags",
                    confirmLabel: "Save",
                    initialSelection: account.tags ?? []
                ) { tagIDs in
                    await store.update(env.api, body: MailboxUpdateBody(tags: tagIDs)) { $0.tags = tagIDs }
                }
            }
            .alert(
                "Something went wrong",
                isPresented: Binding(
                    get: { store.actionError != nil },
                    set: { if !$0 { store.actionError = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(store.actionError ?? "")
            }
    }

    private var disconnectMessage: String {
        switch disconnectReviewed {
        case .cloudSignIn?:
            return "It signed in through Warmbly Cloud, so its mailbox, sign-in and Cloud history stay in your Warmbly Cloud workspace and its Cloud warmup stops. Here, its imported mail, warmup history and scheduled sends are deleted, and this cannot be undone. If Cloud can't be reached, nothing is removed."
        case .cloudEnrolled?:
            return "Warmbly Cloud warms it, so its Cloud enrollment is released first and Cloud's copy of its credential is deleted. \(localRemoval) If Cloud can't be reached, nothing is removed and you can try again."
        default:
            return "\(localRemoval) Switch it off instead if you only want it to stop."
        }
    }

    private var localRemoval: String {
        let revocation: String = switch account.provider {
        case "gmail": "Warmbly's access to the Google account is revoked."
        case "outlook": "The stored Microsoft tokens are destroyed; remove the app in the Microsoft account's privacy settings too."
        default: account.isDelegated
            ? "It stops signing in through its domain's grant; the grant itself stays for its other mailboxes."
            : "The stored SMTP and IMAP credentials are destroyed."
        }
        return "This deletes its imported mail, warmup history, credentials and any scheduled send here, and cannot be undone. \(revocation)"
    }

    /// Reads the Cloud handling before the confirmation, so it says what the disconnect will do.
    private func reviewDisconnect() {
        guard !checkingDisconnect else { return }
        checkingDisconnect = true
        Task {
            defer { checkingDisconnect = false }
            let ownership = await store.checkCloudOwnership(env.api)
            guard let kind = ownership.disconnectKind ?? (store.access.selfHosted == false ? .local : nil) else {
                store.actionError = "Warmbly couldn't confirm whether Warmbly Cloud handles this mailbox, so it wasn't disconnected. Check the Warmbly Cloud section and try again."
                return
            }
            disconnectReviewed = kind
            confirmDisconnect = true
        }
    }

    private func requireDisconnect(_ reviewed: MailboxCloudDisconnect) async throws {
        guard store.access.selfHosted != false else { return }
        let now = await store.checkCloudOwnership(env.api)
        guard let kind = now.disconnectKind else {
            throw WorkspaceIssue("Warmbly couldn't confirm whether Warmbly Cloud handles this mailbox, so nothing was removed. Try again.")
        }
        guard kind == reviewed else {
            disconnectReviewed = nil
            throw WorkspaceIssue("Whether Warmbly Cloud handles this mailbox changed since you confirmed, so nothing was removed. Review the disconnect again.")
        }
    }

    /// What the member may read here, from the session and whether the server is self-hosted.
    private var accessKey: String {
        let s = env.session
        return [s.can(.viewCampaigns), s.can(.viewAnalytics), s.restricted, s.can(.manageEmails)].map { $0 ? "1" : "0" }.joined()
    }

    private func bindAccess() async {
        let s = env.session
        var hosting = selfHosted
        if hosting == nil {
            hosting = await StoreServer.selfHosted(env.api)
            selfHosted = hosting
        }
        // An unanswered self-hosting check still reads the link: a hosted server answers it with 501.
        store.bind(owner: s.workspaceOwner, access: MailboxDetailAccess(
            view: s.can(.viewCampaigns),
            analytics: s.can(.viewAnalytics),
            history: s.can(.viewAnalytics) && !s.restricted,
            manage: s.can(.manageEmails),
            cloud: hosting != false && s.can(.manageEmails),
            selfHosted: hosting
        ))
    }

    /// Back to the list: pops the stack, or empties the detail column beside it.
    private func leave() {
        if let closeDetail { closeDetail() } else { dismiss() }
    }

    // MARK: Hero

    private var hero: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 14) {
                MailboxAvatar(email: account.email, avatarURL: account.avatarURL, brand: account.brand, seed: account.id, size: 48, ring: WTheme.canvas)
                VStack(alignment: .leading, spacing: 7) {
                    Text(account.email)
                        .displayFont(24)
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                        .textSelection(.enabled)
                    HStack(spacing: 8) {
                        heroStatusPill
                        Text(heroMetaLine)
                            .font(WFont.meta(11.5))
                            .foregroundStyle(WTheme.inkSecondary)
                            .lineLimit(1)
                    }
                    ResourceViewers(resource: store.presenceKey)
                }
            }
            heroStats
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 18)
    }

    /// Connection + warmup state in one hairline chip.
    private var heroStatusPill: some View {
        let headline = warmupHeadline
        return HStack(spacing: 6) {
            LiveDot(
                color: headline.warming ? Tone.orange.color : account.statusTone.color,
                size: 6,
                pulsing: headline.warming
            )
            Text(account.statusLabel)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WTheme.ink)
            Text("· \(headline.title.lowercased())")
                .font(.system(size: 12))
                .foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(WTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
    }

    private var heroMetaLine: String {
        if let name = account.name, !name.isEmpty {
            return "\(account.providerLabel) · \(name)"
        }
        return account.providerLabel
    }

    /// Today's campaign count against the reported cap, the count alone without one, and a dash unless it is today's.
    private static func sentToday(_ usage: MailboxDailyUsage?) -> String {
        guard let usage, usage.isToday, let sent = usage.campaignSent else { return "–" }
        return usage.campaignLimit.map { "\(sent)/\($0)" } ?? "\(sent)"
    }

    private var heroStats: some View {
        let usage = store.analytics?.dailyUsage
        return HStack(spacing: 10) {
            AirStatChip(
                value: health?.score.map { "\($0)" } ?? "–",
                label: "Health",
                symbol: "heart.fill"
            )
            AirStatChip(
                value: Self.sentToday(usage),
                label: "Sent today",
                symbol: "paperplane.fill"
            )
            AirStatChip(
                value: warmupFacts.today ?? "–",
                label: "Warmup",
                symbol: "flame.fill"
            )
        }
    }

    // MARK: Content

    /// Horizontal page swipe between tabs, synced with the pill bar.
    private var content: some View {
        TabView(selection: $tab) {
            overviewTab
                .tag(MailboxDetailTab.overview)
            warmupTab
                .tag(MailboxDetailTab.warmup)
            sendingTab
                .tag(MailboxDetailTab.sending)
            setupTab
                .tag(MailboxDetailTab.setup)
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .animation(.snappy, value: tab)
    }

    // MARK: Overview tab

    private var overviewTab: some View {
        List {
            if let issue = store.rowIssue {
                Section {
                    MailboxNote(text: "Couldn't refresh this mailbox, so it may be out of date. Pull to try again. \(issue)", tone: .amber, symbol: "arrow.clockwise")
                }
            }
            if let partner = store.partner {
                Section {
                    MailboxFactRow(label: "Your partner allows", value: partner.enablementLabel)
                    if partner.managed == true {
                        MailboxNote(text: "Your partner attached this mailbox, so it is reconnected or removed from their workspace.")
                    }
                } header: {
                    EyebrowLabel("Partner")
                }
            }
            if let health {
                healthSection(health)
            } else {
                Section {
                    if store.access.analytics {
                        switch store.analyticsLoad {
                        case .loading:
                            HStack(spacing: 10) {
                                ProgressView().controlSize(.small)
                                Text("Reading health…").font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary)
                            }
                            .frame(minHeight: 44)
                        case .failed, .denied, .idle:
                            analyticsGap("health")
                        case .loaded, .empty:
                            Text("Health data isn't available yet.")
                                .font(.system(size: 14))
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                    } else {
                        MailboxNote(text: "Health, sending pauses and today's usage come from analytics, which takes the View analytics permission.", symbol: "lock")
                    }
                } header: {
                    EyebrowLabel("Health")
                }
            }
            AdvisorEntityStrip(store: advisor, kind: .mailbox, id: account.id)
            MailboxSendStateSection(store: store, action: action, canManage: canManage) { showReconnect = true }
            MailboxSyncSection(store: store, action: action, canManage: canManage)
            MailboxCloudSection(store: store)
        }
        .mailboxListChrome()
        .refreshable { await store.loadAll(env.api, canManage: canManage) }
        .advisorEntityFindings(advisor, kind: .mailbox, id: account.id)
    }

    // MARK: Sending tab

    private var sendingTab: some View {
        List {
            MailboxBehaviorSection(store: store, canManage: canManage)
            limitsSection
            MailboxIdentitySection(store: store, action: action, canManage: canManage)
            MailboxTrackingSection(store: store, action: action, canManage: canManage)
        }
        .mailboxListChrome()
        .refreshable { await store.loadAll(env.api, canManage: canManage) }
    }

    private func healthSection(_ health: MailboxHealth) -> some View {
        Section {
            HStack(spacing: 14) {
                HealthRing(score: health.score, tone: health.tone, size: 46)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        LiveDot(color: health.tone.color, size: 6, pulsing: false)
                        Text(health.label)
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(WTheme.ink)
                    }
                    Text("Health score")
                        .font(WFont.meta(10, weight: .medium))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                Spacer()
            }
            .padding(.vertical, 6)
            if let issues = health.issues, !issues.isEmpty {
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(WTheme.warning)
                        Text(issue)
                            .font(.system(size: 14))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
            if let errors = store.analytics?.errors, !errors.isEmpty {
                ForEach(errors) { error in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        LiveDot(color: error.tone.color, size: 6, pulsing: false)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(error.title ?? "Issue")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(WTheme.ink)
                            if let message = error.message {
                                Text(message)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(WTheme.inkSecondary)
                            }
                            if let action = error.actionRequired, !action.isEmpty {
                                Text(action)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(WTheme.inkSecondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            EyebrowLabel("Health")
        }
    }

    // MARK: Warmup tab

    private var warmupTab: some View {
        List {
            MailboxBanSection(store: store, canManage: canManage)
            warmupSection
            MailboxWarmupHistorySection(store: store)
            MailboxWarmupSettingsSection(store: store, canManage: canManage)
            if store.warmupOwner == .local || store.warmupOwner == .unknown {
                MailboxWarmupOptionsSection(store: store, action: action, canManage: canManage)
            }
            MailboxParticipationSection(store: store, action: action, canManage: canManage)
        }
        .mailboxListChrome()
        .refreshable { await store.loadAll(env.api, canManage: canManage) }
    }

    @ViewBuilder
    private var warmupSection: some View {
        let facts = warmupFacts
        Section {
            if facts.reported {
                HStack(spacing: 0) {
                    warmupStat(facts.today ?? "–", label: facts.source == .cloud ? "Cloud today" : "Today")
                    Rectangle().fill(WTheme.hairline).frame(width: 1)
                    warmupStat(facts.ceiling.map { "\($0)" } ?? "–", label: "Ceiling /day")
                        .padding(.leading, 14)
                    Rectangle().fill(WTheme.hairline).frame(width: 1)
                    warmupStat(facts.daysActive.map { "\($0)" } ?? "–", label: "Days warming")
                        .padding(.leading, 14)
                }
                .padding(.vertical, 8)
            }
            // No count stands in for a Cloud report that is pending or missing.
            if facts.source == .cloud, !facts.reported {
                MailboxNote(text: "Warmbly Cloud hasn't reported today's warmup numbers for this mailbox yet, so none are shown.", symbol: "cloud")
            }
            if facts.source == .local, store.access.analytics, store.analytics == nil {
                analyticsGap("warmup numbers")
            }
            let headline = warmupHeadline
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                LiveDot(color: headline.color, size: 6, pulsing: false)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline.title)
                        .font(.system(size: 14.5))
                        .foregroundStyle(WTheme.ink)
                    if let detail = headline.detail {
                        Text(detail)
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }

            // This server's standing describes local warmup; a Cloud-warmed mailbox shows only what Cloud reported.
            if let wh = store.analytics?.warmupHealth, wh.isDegraded, facts.source == .local || wh.source == "cloud" {
                StatusPill(text: wh.stateLabel, tone: wh.tone)
            }

            if let wh = store.analytics?.warmupHealth, facts.source == .local || wh.source == "cloud" {
                if let pool = wh.poolLabel {
                    MailboxFactRow(label: "Pool", value: pool)
                }
                if let reason = wh.reason, !reason.isEmpty, wh.isDegraded {
                    MailboxNote(text: reason, tone: wh.tone)
                }
                if wh.source == "cloud" {
                    MailboxNote(text: "Standing reported by Warmbly Cloud.", symbol: "cloud")
                }
                MailboxPartnerDiversityRows(health: wh)
            }
            if facts.source == .cloud {
                if let reachable = facts.partnerReachable, let target = facts.partnerRampTarget {
                    MailboxNote(text: "Warmbly Cloud's ramp is at \(target) today, but only \(reachable) \(reachable == 1 ? "partner is" : "partners are") available there.", symbol: "person.2")
                }
                if let message = facts.sendFailure {
                    MailboxNote(text: "Warmbly Cloud's newest warmup send was refused: \(message)", tone: .rose, symbol: "exclamationmark.triangle")
                }
            }
            // This server's ramp, partner and next-send notes describe local warmup only.
            if facts.source == .local, let ws = store.analytics?.warmupStatus {
                if let hold = ws.rampHold, let until = hold.resumesAt {
                    MailboxNote(
                        text: "Recent junk placements are holding the ramp until \(until.formatted(date: .abbreviated, time: .shortened))"
                            + (hold.volumeCut == true ? ", and today's target is trimmed." : "."),
                        tone: .amber, symbol: "pause.circle"
                    )
                }
                if let limit = ws.partnerLimit, let reachable = limit.reachable, let target = limit.rampTarget {
                    MailboxNote(text: "The ramp is at \(target) today, but only \(reachable) \(reachable == 1 ? "partner is" : "partners are") available. It sends more as partners free up.", symbol: "person.2")
                }
                if let failure = ws.sendFailure, let message = failure.message {
                    MailboxNote(text: "The newest warmup send was refused: \(message)", tone: .rose, symbol: "exclamationmark.triangle")
                }
                if let next = ws.nextSendAt, account.isWarmingActive, !switchedOff {
                    MailboxFactRow(label: "Next warmup send", value: WFormat.relative(next))
                }
            }
            if facts.source == .local, !switchedOff, store.analytics?.inCampaign == true, !account.isWarmingActive, account.diagnosticSendingAllowed {
                MailboxNote(text: "A low-volume health-check warmup keeps running while this mailbox backs a live campaign.")
            }

            if canManage {
                warmupControls
                    .listRowSeparator(.hidden)
            }
        } header: {
            EyebrowLabel("Warmup")
        }
    }

    private func warmupStat(_ value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(WFont.meta(10, weight: .medium))
                .foregroundStyle(WTheme.inkTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value)
                .font(.system(size: 26, weight: .regular))
                .tracking(-0.9)
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct WarmupHeadline {
        let title: String
        let detail: String?
        let color: Color
        let warming: Bool
    }

    /// Cloud's numbers for an enrolled mailbox, this server's when it warms locally, and none while that is unknown.
    private var warmupFacts: MailboxWarmupFacts {
        if case .cloud(let row) = store.cloudOwnership { return MailboxWarmupFacts(cloud: row) }
        guard store.warmupOwner == .local else { return .unknown }
        return MailboxWarmupFacts(local: store.analytics?.warmupStatus, usage: store.analytics?.dailyUsage, ceiling: account.warmupMax)
    }

    /// The mailbox itself is switched off here, so local warmup can't start or resume until it is back on.
    private var switchedOff: Bool { account.status.map { $0 != "active" } ?? false }

    /// Cloud's own report when Cloud warms the mailbox; nothing is claimed while that is unknown.
    private var warmupHeadline: WarmupHeadline {
        let review = store.warmupReview
        switch review.owner {
        case .cloud:
            let activity = review.cloud ?? .unreported
            return WarmupHeadline(title: "Warmbly Cloud: \(activity.title.lowercased())", detail: nil, color: activity.tone, warming: activity == .active)
        case .settling:
            let activity = review.cloud ?? .unreported
            return WarmupHeadline(title: "Warmbly Cloud: \(activity.title.lowercased())", detail: store.settlingReason, color: WTheme.warning, warming: false)
        case .unknown:
            return WarmupHeadline(title: "Warmup unconfirmed", detail: "Waiting to learn whether Warmbly Cloud warms this mailbox.", color: WTheme.inkTertiary, warming: false)
        case .local:
            let state = account.warmupState
            if account.isWarmupStoppedBySwitch {
                let setting = switch state {
                case .active: "warm"
                case .receiveOnly: "receive only"
                case .paused, .off: "stay paused"
                }
                return WarmupHeadline(title: "Warmup stopped: mailbox off", detail: "Set to \(setting) once the mailbox is switched back on.", color: WTheme.inkTertiary, warming: false)
            }
            return WarmupHeadline(title: state.title, detail: state.detail, color: state == .off ? WTheme.inkTertiary : state.tone.color, warming: state == .active)
        }
    }

    @ViewBuilder
    private var warmupControls: some View {
        if store.warmupOwner == .unknown {
            MailboxNote(text: "Warmup controls wait until Warmbly knows whether Warmbly Cloud warms this mailbox.", tone: .amber, symbol: "questionmark.circle")
            checkCloudButton
        } else if store.warmupOwner == .settling {
            // The headline already gives the reason; local and Cloud controls both wait.
            checkCloudButton
        } else if store.partner?.enablement == "off" {
            MailboxNote(text: "Your partner switched this mailbox off, so warmup stays off until they turn it back on.", symbol: "lock")
        } else {
            lifecycleButtons
        }
    }

    @ViewBuilder
    private var lifecycleButtons: some View {
        VStack(spacing: 10) {
            let review = store.warmupReview
            if review.owner == .cloud {
                // Cloud's own report decides; pause and resume relay there, stop does not.
                if let activity = review.cloud, activity.pausable {
                    if activity.resumes {
                        // Cloud's resume turns warmup on from off, receiving included, as this server's does.
                        resumeButton(review, verb: "resume", fromOff: activity == .off)
                    } else {
                        pauseButton(review)
                    }
                }
                Text("Warmbly Cloud runs this mailbox's warmup: \(review.cloud?.title.lowercased() ?? "status unavailable"). Pausing or resuming here changes it in Cloud. To stop Cloud warmup, remove it from Warmbly Cloud.")
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkSecondary)
            } else if let state = review.local {
                switch state {
                case .active:
                    pauseButton(review)
                case .paused, .receiveOnly, .off:
                    if switchedOff {
                        Text("This mailbox is switched off, so warmup can't be \(state == .off ? "started" : "resumed") until it's switched back on.")
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        resumeButton(review, verb: state.resumeAction ?? "resume", fromOff: state == .off)
                    }
                }
                if state != .off { stopButton }
            }
        }
        .padding(.vertical, 6)
    }

    private var checkCloudButton: some View {
        Button {
            guard !checkingCloud else { return }
            checkingCloud = true
            Task {
                await store.loadCloud(env.api)
                await store.loadAccount(env.api)
                checkingCloud = false
            }
        } label: {
            HStack(spacing: 8) {
                if checkingCloud { ProgressView().controlSize(.small) }
                Text(checkingCloud ? "Checking…" : "Check Warmbly Cloud again")
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(OutlineButtonStyle(size: .regular, fullWidth: true))
        .disabled(checkingCloud)
    }

    /// Why the health read is missing, with a retry; nil while it is current or loading for the first time.
    @ViewBuilder
    private func analyticsGap(_ subject: String) -> some View {
        switch store.analyticsLoad {
        case .failed(let message):
            MailboxNote(text: "Couldn't read this mailbox's \(subject), so none is shown. \(message)", tone: .amber, symbol: "exclamationmark.triangle")
            retryAnalyticsButton
        case .denied:
            MailboxNote(text: "Your role can't read this mailbox's \(subject).", symbol: "lock")
        case .idle where store.access.analytics && store.analytics == nil:
            retryAnalyticsButton
        default:
            EmptyView()
        }
    }

    private var retryAnalyticsButton: some View {
        Button {
            Task { await store.loadAnalytics(env.api) }
        } label: {
            Label("Try again", systemImage: "arrow.clockwise").frame(minHeight: 44)
        }
        .disabled(store.analyticsLoad == .loading)
    }

    private func pauseButton(_ review: MailboxWarmupLifecycleReview) -> some View {
        Button {
            lifecycle("pause", reviewed: review)
        } label: {
            Label("Pause warmup", systemImage: "pause.fill")
        }
        .buttonStyle(OutlineButtonStyle(size: .regular, fullWidth: true))
    }

    private func resumeButton(_ review: MailboxWarmupLifecycleReview, verb: String, fromOff: Bool) -> some View {
        Button {
            pendingStart = PendingWarmupStart(verb: verb, fromOff: fromOff, review: review)
        } label: {
            Label(verb == "start" ? "Start warmup" : "Resume warmup", systemImage: "flame.fill")
        }
        .buttonStyle(InkButtonStyle(size: .regular, fullWidth: true))
    }

    private func lifecycle(_ verb: String, reviewed: MailboxWarmupLifecycleReview) {
        action.run({ try await store.warmupLifecycle(env.api, verb, reviewed: reviewed) }, in: env.session.currentOrgID)
    }

    private var stopButton: some View {
        Button(role: .destructive) {
            stopReview = store.warmupReview
        } label: {
            Label("Stop warmup", systemImage: "stop.fill")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WTheme.negative)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Shared editing controls

    /// One exact field committed on Done as a sparse PATCH of only that key; nothing is sent while typing.
    private func limitField(
        _ title: String,
        helper: String,
        value: Int?,
        range: ClosedRange<Int>,
        unit: String,
        format: ((Int) -> String)? = nil,
        steps: [Int],
        write: @escaping (inout MailboxUpdateBody, Int) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            PreciseIntegerField(title: title, state: PreciseIntegerState(value), range: range, unit: unit, format: format,
                                steps: steps, note: helper, disabled: !canManage || action.busy) { next in
                guard let next, next != value else { return }
                var body = MailboxUpdateBody()
                write(&body, next)
                action.run({ try await store.patch(env.api, body) }, in: env.session.currentOrgID)
            }
            Text(helper)
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.vertical, 4)
    }

    // MARK: Setup tab (domain auth + identity details)

    private var setupTab: some View {
        List {
            senderProfileSection
            tagsSection
            authSection
            MailboxCertificatesSection(store: store, action: action, canManage: canManage)
            MailboxHandlingSection(store: store, action: action, canManage: canManage)
            identitySection
            if canManage {
                dangerSection
            }
        }
        .mailboxListChrome()
        .refreshable { await store.loadAll(env.api, canManage: canManage) }
    }

    // MARK: Sender profile (editable)

    private var senderProfileSection: some View {
        Section {
            fieldRow("Display name") {
                TextField("Sender name", text: $displayName)
                    .focused($focusedField, equals: .name)
                    .submitLabel(.done)
                    .onSubmit { saveDisplayName() }
                    .disabled(!canManage)
            }
            VStack(alignment: .leading, spacing: 4) {
                fieldRow("Reply-to") {
                    TextField(account.email, text: $replyTo)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .replyTo)
                        .submitLabel(.done)
                        .onSubmit { saveReplyTo() }
                        .disabled(!canManage)
                }
                Text("Where replies land. Empty uses the mailbox address.")
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkTertiary)
            }
        } header: {
            EyebrowLabel("Sender profile")
        }
    }

    private func fieldRow<Field: View>(_ label: String, @ViewBuilder field: () -> Field) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(WFont.meta(10.5, weight: .medium))
                .foregroundStyle(WTheme.inkTertiary)
                .frame(width: 96, alignment: .leading)
            field()
                .font(.system(size: 15))
                .foregroundStyle(WTheme.ink)
        }
        .padding(.vertical, 4)
    }

    private func seedFieldsIfNeeded() {
        guard !fieldsSeeded else { return }
        displayName = account.name ?? ""
        replyTo = account.replyTo ?? ""
        fieldsSeeded = true
    }

    private func saveDisplayName() {
        let trimmed = displayName.trimmingCharacters(in: .whitespaces)
        guard trimmed != (account.name ?? "") else { return }
        Task {
            await store.update(env.api, body: MailboxUpdateBody(name: trimmed)) { $0.name = trimmed }
            displayName = store.account.name ?? trimmed
        }
    }

    private func saveReplyTo() {
        let trimmed = replyTo.trimmingCharacters(in: .whitespaces)
        guard trimmed != (account.replyTo ?? "") else { return }
        Task {
            // Empty string clears reply-to; replies go to the mailbox itself.
            await store.update(env.api, body: MailboxUpdateBody(replyTo: trimmed)) { $0.replyTo = trimmed }
            replyTo = store.account.replyTo ?? ""
        }
    }

    // MARK: Tags (editable)

    /// The account's tag ids resolved against the session registry; unknown
    /// (deleted) ids are hidden.
    private var accountTagGroups: [UserGroup] {
        let known = env.session.user?.tags ?? []
        return (account.tags ?? [])
            .compactMap { id in known.first { $0.id == id } }
            .sorted { ($0.position ?? 0) < ($1.position ?? 0) }
    }

    private var tagsSection: some View {
        Section {
            Button {
                showTagPicker = true
            } label: {
                HStack(spacing: 12) {
                    if accountTagGroups.isEmpty {
                        Text("No tags")
                            .font(.system(size: 14.5))
                            .foregroundStyle(WTheme.inkTertiary)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(accountTagGroups) { tag in
                                    tagChip(tag)
                                }
                            }
                        }
                    }
                    Spacer(minLength: 8)
                    if canManage {
                        Text("Edit")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(WTheme.ink)
                    }
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canManage)
            Text("Campaigns can pick senders by tag.")
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkTertiary)
        } header: {
            EyebrowLabel("Tags")
        }
    }

    private func tagChip(_ tag: UserGroup) -> some View {
        let tint = Color(uniboxHex: tag.color) ?? WTheme.accent
        return HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(tag.name ?? "Tag")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(WTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
    }

    // MARK: Sending limits (editable)

    private var limitsSection: some View {
        Section {
            limitField(
                "Daily campaign cap", helper: "Shared ceiling across all campaigns, not a daily target. Default 50; raise only with good reputation.",
                value: account.campaignLimit, range: 0...5000, unit: "a day", steps: [1, 10, 100],
                write: { $0.campaignLimit = $1 }
            )
            if (account.campaignLimit ?? 0) > 100 {
                MailboxNote(
                    text: "Above 100 a day from one mailbox needs positive reputation signals and low complaints. More healthy mailboxes is the safer way to add volume.",
                    tone: .amber, symbol: "exclamationmark.triangle"
                )
            }
            limitField(
                "Minimum gap", helper: "Smallest delay between two sends from this mailbox, in seconds.",
                value: account.minWaitTime, range: 0...86_400, unit: "seconds", format: PreciseInteger.duration, steps: [1, 30, 60, 3600],
                write: { $0.minWaitTime = $1 }
            )
            if store.behavior?.enabled == true {
                MailboxNote(
                    text: "Sending behaviour is on, so it draws a fresh delay for every send instead of this gap, and the lower of its daily range and this cap applies.",
                    tone: .amber, symbol: "info.circle"
                )
            }
        } header: {
            EyebrowLabel("Sending limits")
        }
    }

    // MARK: Danger zone

    @ViewBuilder
    private var dangerSection: some View {
        if let reason = store.removalLockReason {
            Section {
                MailboxNote(text: reason, tone: .amber, symbol: "lock")
            } header: {
                EyebrowLabel("Danger zone")
            }
        } else {
            disconnectSection
        }
    }

    private var disconnectSection: some View {
        Section {
            Button(role: .destructive) {
                reviewDisconnect()
            } label: {
                Text(checkingDisconnect ? "Checking Warmbly Cloud…" : "Disconnect mailbox")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.negative)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .overlay(Capsule().strokeBorder(WTheme.negative.opacity(0.3), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(TapScaleStyle())
            .disabled(checkingDisconnect)
            .listRowSeparator(.hidden)
            .padding(.vertical, 4)
            if store.cloudOwnership.isEnrolled {
                MailboxNote(text: store.cloudRow?.flag("managed") == true
                    ? "Signed in through Warmbly Cloud: disconnecting here leaves its mailbox and sign-in in your Cloud workspace."
                    : "Warmbly Cloud warms it: disconnecting releases its Cloud enrollment and Cloud's copy of its credential first.", symbol: "cloud")
            }
        } header: {
            EyebrowLabel("Danger zone")
        }
    }

    @ViewBuilder
    private var authSection: some View {
        Section {
            if let state = account.authState, state != "unknown", store.authCheck == nil {
                MailboxFactRow(
                    label: "Recorded",
                    value: (state == "passing" ? "Passing" : "Failing") + (account.authCheckedAt.map { ", \(WFormat.relative($0))" } ?? "")
                )
                if state == "failing", let reason = account.authReason, !reason.isEmpty {
                    MailboxNote(text: reason, tone: .rose)
                }
            }
            if let auth = store.authCheck {
                if auth.lookupError == true {
                    MailboxNote(text: "DNS could not answer, so the result is unknown rather than failing. Try again shortly.", tone: .amber)
                }
                authRow("SPF", state: auth.spfFound == true ? .found : .missing)
                authRow("DKIM", state: auth.dkimFound == true ? .found : .undetermined)
                authRow("DMARC", state: auth.dmarcFound == true ? .found : .missing,
                        detail: auth.dmarcInherited == true ? "From \(auth.dmarcDomain ?? "the parent domain")" : (auth.dmarcPolicy ?? ""))
                if let summary = auth.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                }
                MailboxNote(text: "This reads DNS only. It does not prove how a sent message authenticates or where it lands.")
            } else {
                Text("Check \(account.senderDomain) for SPF, DKIM, and DMARC alignment.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
            }
            HStack(spacing: 10) {
                Button {
                    Task { await store.runAuthCheck(env.api) }
                } label: {
                    if store.isCheckingAuth {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(store.authCheck == nil ? "Check now" : "Re-check")
                    }
                }
                .buttonStyle(OutlineButtonStyle(size: .small))
                .disabled(store.isCheckingAuth)
                if canManage, account.authState == "failing" || store.analytics?.sendRecoveryReason == "domain_auth" {
                    // Recording the verdict is what lifts the cold-send and warmup gate after a DNS fix.
                    Button("Record result") {
                        action.run({ try await store.recordAuthCheck(env.api) }, in: env.session.currentOrgID)
                    }
                    .buttonStyle(InkButtonStyle(size: .small))
                }
            }
            .listRowSeparator(.hidden)
        } header: {
            EyebrowLabel("Domain authentication")
        }
    }

    private enum AuthRecordState { case found, missing, undetermined }

    /// A DKIM miss is "not found at the probed selectors", never "missing".
    private func authRow(_ label: String, state: AuthRecordState, detail: String? = nil) -> some View {
        let ok = state == .found
        return HStack(spacing: 12) {
            IconTile(symbol: ok ? "checkmark.seal.fill" : state == .undetermined ? "questionmark.circle" : "xmark.circle",
                     tone: ok ? .emerald : state == .undetermined ? .amber : .slate, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(WFont.meta(14, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                if let detail, !detail.isEmpty {
                    Text(detail).font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary)
                }
            }
            Spacer()
            HStack(spacing: 6) {
                LiveDot(color: ok ? WTheme.positive : WTheme.inkTertiary, size: 6, pulsing: false)
                Text(ok ? "Found" : state == .undetermined ? "Not confirmed" : "Missing")
                    .font(WFont.meta(10.5, weight: .medium))
                    .foregroundStyle(WTheme.inkSecondary)
            }
        }
        .padding(.vertical, 2)
    }

    // Name, reply-to, cap and gap moved into the editable sections above.
    private var identitySection: some View {
        Section {
            detailRow("Provider", value: account.providerLabel)
            detailRow("Signs in with", value: signInLabel)
            if account.purchased == true {
                detailRow("Source", value: account.isLivePurchase ? "Bought through Warmbly" : "Bought, subscription ended")
            } else if let vendor = account.vendor, !vendor.isEmpty {
                detailRow("Imported from", value: vendor.capitalized)
            }
            if let synced = account.lastSyncedAt {
                detailRow("Last synced", value: WFormat.relative(synced))
            }
            if let created = account.createdAt {
                detailRow("Connected", value: WFormat.relative(created))
            }
        } header: {
            EyebrowLabel("Details")
        }
    }

    private var signInLabel: String {
        switch account.authMethod {
        case "delegated": return "Domain grant"
        case "app_password": return "App password"
        case "oauth": return "Provider sign-in"
        case "password": return "SMTP and IMAP login"
        default: return account.isOAuth ? "Provider sign-in" : "SMTP and IMAP login"
        }
    }

    private func detailRow(_ label: String, value: String) -> some View {
        LabeledContent {
            Text(value)
                .font(WFont.meta(12.5))
                .foregroundStyle(WTheme.inkSecondary)
        } label: {
            Text(label)
                .font(.system(size: 15))
                .foregroundStyle(WTheme.ink)
        }
    }
}

private extension View {
    /// Plain list on the canvas with hairline separators.
    func mailboxListChrome() -> some View {
        listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(WTheme.canvas)
            .listRowSeparatorTint(WTheme.hairline)
            .listSectionSeparator(.hidden)
    }
}

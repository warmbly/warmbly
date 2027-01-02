import SwiftUI

struct CampaignToggleAction {
    let title: String
    let icon: String
    let isStart: Bool
}

/// A section a link asked for, taken once so coming back to the overview never opens it again.
@MainActor
final class CampaignSectionRequest {
    private var section: CampaignLinkSection?

    init(_ section: CampaignLinkSection) {
        self.section = section == .overview ? nil : section
    }

    func take() -> CampaignLinkSection? {
        defer { section = nil }
        return section
    }
}

/// The member, workspace and sign-in a campaign write was chosen under; it never goes out under another.
struct CampaignWriteScope: Equatable, Sendable {
    let owner: WorkspaceOwner
    let identity: Int
}

@MainActor
@Observable
final class CampaignDetailStore {
    /// What the screen shows: the server's last answer with the edits still on their way applied over it.
    private(set) var campaign: Campaign
    private(set) var isToggling = false
    private(set) var isDeleting = false
    /// Quick edits not yet answered.
    private(set) var savingCount = 0
    var actionError: String?

    /// The server's last answer.
    @ObservationIgnored private var confirmed: Campaign
    @ObservationIgnored private var pending: [PendingEdit] = []
    @ObservationIgnored private var nextEditID = 0
    /// The write queue's last link: each PATCH waits for the one before, so they land in order.
    @ObservationIgnored private var tail: Task<Void, Never>?
    /// Bumped by every answered write, so a refresh read before it never overwrites it.
    @ObservationIgnored private var writeEpoch = 0
    /// The member and workspace the screen is open for; nil refuses writes until the screen binds again.
    @ObservationIgnored private(set) var owner: WorkspaceOwner?

    private struct PendingEdit {
        let id: Int
        let mutate: (inout Campaign) -> Void
    }

    init(campaign: Campaign) {
        self.campaign = campaign
        confirmed = campaign
    }

    /// Binds writes to the member and workspace on screen; another one drops what was queued for the old.
    func bind(_ owner: WorkspaceOwner?) {
        guard owner != self.owner else { return }
        if self.owner != nil {
            pending = []
            recompute()
        }
        self.owner = owner
    }

    /// The scope for a write chosen now, or nil when nothing is bound.
    func writeScope(_ api: APIClient) async -> CampaignWriteScope? {
        guard let owner else { return nil }
        let identity = await api.identity
        guard owner == self.owner else { return nil }
        return CampaignWriteScope(owner: owner, identity: identity)
    }

    private static func bound<T: Sendable>(_ scope: CampaignWriteScope, _ body: () async throws -> T) async throws -> T {
        try await WorkspaceContext.$identity.withValue(scope.identity) {
            try await WorkspaceContext.$owner.withValue(scope.owner) { try await body() }
        }
    }

    private func recompute() {
        var shown = confirmed
        for edit in pending { edit.mutate(&shown) }
        withAnimation(.snappy) { campaign = shown }
    }

    /// Adopts the server's row; edits still on their way stay on top of it.
    private func adopt(_ fresh: Campaign) {
        guard fresh.id == confirmed.id else { return }
        confirmed = fresh
        recompute()
    }

    func refresh(_ api: APIClient) async {
        guard let owner else { return }
        let epoch = writeEpoch
        let id = confirmed.id
        do {
            let fresh: Campaign = try await WorkspaceContext.$owner.withValue(owner) { try await api.get("campaigns/\(id)") }
            // A write answered meanwhile is newer than this read.
            guard owner == self.owner, epoch == writeEpoch else { return }
            adopt(fresh)
        } catch {
            // A refresh that fails keeps what is shown; the screen's own reads say when access is gone.
        }
    }

    /// Optimistic sequential PATCHes that roll back only the failed change; `scope` is captured at choice so a debounced save can't reach another context.
    @discardableResult
    func update(_ api: APIClient, body: CampaignUpdateBody, scope: CampaignWriteScope? = nil,
                mutate: @escaping (inout Campaign) -> Void) async -> Bool {
        let chosen: CampaignWriteScope?
        if let scope { chosen = scope } else { chosen = await writeScope(api) }
        guard let chosen, chosen.owner == owner else {
            actionError = WorkspaceAsk<Void>.outdated
            return false
        }
        nextEditID += 1
        let editID = nextEditID
        pending.append(PendingEdit(id: editID, mutate: mutate))
        savingCount += 1
        recompute()
        let id = confirmed.id
        let previous = tail
        let link = Task { @MainActor [weak self] () -> Bool in
            await previous?.value
            guard let self else { return false }
            defer { self.savingCount -= 1 }
            // Bound to another member or workspace since it was chosen: it is dropped, never retargeted.
            guard chosen.owner == self.owner else {
                self.pending.removeAll { $0.id == editID }
                self.recompute()
                return false
            }
            do {
                let fresh: Campaign = try await Self.bound(chosen) { try await api.patch("campaigns/\(id)", body: body) }
                self.writeEpoch += 1
                self.pending.removeAll { $0.id == editID }
                // Rebound since it was sent: the answer belongs to the old scope and is not this screen's.
                guard chosen.owner == self.owner else {
                    self.recompute()
                    return false
                }
                // Another campaign in the answer: the edit is taken back and the server's row read again.
                guard fresh.id.lowercased() == id.lowercased() else {
                    self.recompute()
                    self.actionError = "The server answered with a different campaign, so the change wasn't kept."
                    await self.refresh(api)
                    return false
                }
                self.adopt(fresh)
                return true
            } catch {
                self.writeEpoch += 1
                self.pending.removeAll { $0.id == editID }
                self.recompute()
                switch error {
                case is CancellationError, RequestScopeError.signedOut:
                    break
                default:
                    if chosen.owner == self.owner { self.actionError = error.localizedDescription }
                }
                // Whether it landed is not always known; show what the server has.
                if chosen.owner == self.owner, CampaignReadFailure.classify(error) == .transient { await self.refresh(api) }
                return false
            }
        }
        tail = Task { _ = await link.value }
        return await link.value
    }

    /// Waits until no quick edit is still on its way, including ones queued while waiting.
    func settle() async {
        var waited: Task<Void, Never>?
        while let last = tail, last != waited {
            await last.value
            waited = last
        }
    }

    /// Quick pause after the member confirmed it; a start always goes through the launch review.
    func pause(_ api: APIClient) async {
        guard !isToggling, !isDeleting else { return }
        isToggling = true
        defer { isToggling = false }
        guard let chosen = await writeScope(api), chosen.owner == owner else {
            actionError = WorkspaceAsk<Void>.outdated
            return
        }
        // Edits queued before the pause land first.
        await tail?.value
        let id = confirmed.id
        do {
            let _: CampaignActionResponse = try await Self.bound(chosen) { try await api.post("campaigns/\(id)/stop") }
        } catch is CancellationError {
            return
        } catch RequestScopeError.signedOut {
            return
        } catch {
            // Preconditions (60s cooldown) come back as 400s with a specific message; show it verbatim.
            actionError = error.localizedDescription
        }
        // Read either way: an unanswered pause may still have landed.
        writeEpoch += 1
        await refresh(api)
    }

    /// A start confirmed in the launch review: every queued edit lands, then the guard checks the campaign again and posts.
    func start(_ api: APIClient, scope: CampaignWriteScope, attempt: CampaignLaunchAttempt) async -> CampaignStartOutcome {
        guard !isToggling, !isDeleting else { return .cancelled }
        // Held before the first await, so a second press or a pause can't run alongside it.
        isToggling = true
        defer { isToggling = false }
        guard scope.owner == owner, attempt.reviewed.campaign.id == confirmed.id else { return .outdated }
        await settle()
        guard scope.owner == owner else { return .outdated }
        guard savingCount == 0 else {
            return .changed("An edit to this campaign was still saving, so nothing was sent. Check the fresh review, then start again.")
        }
        let outcome = await CampaignLaunchGuard.run(api, scope: scope, attempt: attempt)
        guard outcome != .outdated, outcome != .cancelled else { return outcome }
        // Read either way: a refused or unanswered start can still move the status server-side.
        writeEpoch += 1
        await refresh(api)
        return outcome
    }

    /// DELETE is scoped to the workspace; a 404 means it is already gone or belongs elsewhere.
    func delete(_ api: APIClient, scope: CampaignWriteScope? = nil) async throws {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        let chosen: CampaignWriteScope?
        if let scope { chosen = scope } else { chosen = await writeScope(api) }
        guard let chosen, chosen.owner == owner else { throw RequestScopeError.workspaceChanged }
        let id = confirmed.id
        do {
            let _: EmptyBody = try await Self.bound(chosen) { try await api.delete("campaigns/\(id)") }
        } catch let error as APIError {
            if case let .server(status, _) = error, status == 404 {
                throw CampaignActionError.notFound("This campaign was already deleted or is no longer in this workspace.")
            }
            throw error
        }
    }
}

/// Campaign hub: a canvas header with status + start/pause and headline
/// volume, then a flat full-bleed list: rates as bare stat columns, a live
/// chart, and hairline rows to browse (Leads / Sequence / Senders), tune
/// sending inline, and open Schedule / Settings. Sub-pages push on the
/// Campaigns tab's NavigationStack.
struct CampaignDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeDetail) private var closeDetail

    @State private var store: CampaignDetailStore
    @State private var overviewStore = CampaignOverviewStore()
    @State private var stepsStore = CampaignStepsStore()
    @State private var sendersStore = CampaignSendersStore()
    @State private var leadsStore = CampaignLeadsStore()
    @State private var showLeads = false
    /// The pause the member was asked to confirm, fixed when it was asked; starts open the launch review.
    @State private var askedToggle: WorkspaceAsk<CampaignToggleAction>?
    @State private var askedDelete: WorkspaceAsk<String>?
    /// The start being reviewed, fixed to the campaign, member, workspace and sign-in it was opened for.
    @State private var launchRequest: CampaignLaunchRequest?
    @State private var openingLaunch = false
    @State private var deleteError: String?
    @State private var dailyLimit: Int = 50
    @State private var limitSaveTask: Task<Void, Never>?
    /// The limit waiting for taps to stop, with the scope it was chosen under.
    @State private var pendingLimit: (value: Int, scope: CampaignWriteScope)?
    @State private var appeared = false
    /// Advisor recommendations about this campaign, read beside the page.
    @State private var advisor = AdvisorEntityFindings()
    /// The performance share card being previewed.
    @State private var shareRequest: ShareCardRequest?
    @State private var shareRefusal: String?
    @State private var reportOpen = false
    /// The section a link asked for; nil for every other way in.
    private let opening: CampaignSectionRequest?
    /// The subpage a link pushed; popping it clears this.
    @State private var linkedPage: LinkedPage?
    @State private var sectionRefusal: String?

    private enum LinkedPage: Hashable { case settings, schedule, steps, review }
    @Environment(\.scenePhase) private var scenePhase

    init(campaign: Campaign, opening: CampaignSectionRequest? = nil) {
        self.opening = opening
        _store = State(initialValue: CampaignDetailStore(campaign: campaign))
        _dailyLimit = State(initialValue: campaign.dailyLimit ?? 50)
    }

    private var campaign: Campaign { store.campaign }
    /// Numbers count up and the chart draws once the first load lands.
    private var shown: Bool { appeared && overviewStore.hasLoaded }
    private var presenceKey: String { "campaign:\(campaign.id)" }
    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    /// Daily limit and tracking toggles go through PATCH /campaigns/:id, which a restricted member may use in scope.
    private var canManage: Bool { access.editCampaign }

    /// Content leading where row text starts (20 inset + 34 tile + 12 gap), so
    /// hairlines tuck under the text column, Gmail-style.
    private static let rowTextLeading: CGFloat = 66

    var body: some View {
        page
        .confirmationDialog(
            "Pause this campaign?",
            isPresented: Binding(get: { askedToggle != nil }, set: { if !$0 { askedToggle = nil } }),
            titleVisibility: .visible,
            presenting: askedToggle
        ) { ask in
            Button(ask.value.title) { confirmToggle(ask) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Sending stops until you start it again.")
        }
        .confirmationDialog(
            "Delete campaign?",
            isPresented: Binding(get: { askedDelete != nil }, set: { if !$0 { askedDelete = nil } }),
            titleVisibility: .visible,
            presenting: askedDelete
        ) { ask in
            Button("Delete \(ask.value)", role: .destructive) { confirmDelete(ask) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Leads stay in your contacts. This can't be undone.")
        }
        .alert("Couldn't update campaign", isPresented: Binding(
            get: { store.actionError != nil },
            set: { if !$0 { store.actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.actionError ?? "")
        }
        .alert("Couldn't delete campaign", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
        .sheet(item: $launchRequest, onDismiss: { syncDailyLimit() }) { request in
            CampaignLaunchSheet(request: request) { attempt in
                await store.start(env.api, scope: request.scope, attempt: attempt)
            }
        }
        .sheet(item: $shareRequest) { request in
            ShareCardSheet(snapshot: request.snapshot, live: performanceShare)
        }
        .sheet(isPresented: $reportOpen) {
            CampaignClientReportSheet(campaignID: campaign.id, campaignName: campaign.name)
        }
        .alert("Can't share yet", isPresented: Binding(get: { shareRefusal != nil }, set: { if !$0 { shareRefusal = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(shareRefusal ?? "")
        }
        .alert("Not available", isPresented: Binding(get: { sectionRefusal != nil }, set: { if !$0 { sectionRefusal = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(sectionRefusal ?? "")
        }
        .fullScreenCover(isPresented: $showLeads, onDismiss: { leadsStore.exitSelection() }) {
            CampaignLeadsPageView(campaignID: campaign.id, campaignName: campaign.name, store: leadsStore)
        }
    }

    /// The page and what keeps it current; `body` adds the dialogs.
    private var page: some View {
        VStack(spacing: 0) {
            hero
                .frame(maxWidth: .infinity, alignment: .leading)
            Hairline()
            hubList
        }
        .background(alignment: .top) {
            AirSkyWash()
                .frame(height: 320)
                .ignoresSafeArea(edges: .top)
        }
        .background(WTheme.canvas)
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .presenceResource(presenceKey)
        .navigationDestination(item: $linkedPage) { linkedDestination($0) }
        .task {
            appeared = true
            store.bind(env.session.workspaceOwner)
            openLinkedSection()
            await store.refresh(env.api)
            syncDailyLimit()
            // Counts for the browse rows load alongside the analytics.
            async let overview: Void = overviewStore.load(env.api, campaignID: campaign.id, session: env.session)
            async let steps: Void = stepsStore.load(env.api, campaignID: campaign.id)
            _ = await (overview, steps)
            if access.readExtras { await sendersStore.load(env.api, campaignID: campaign.id) }
        }
        .onChange(of: env.realtime.pulse(for: .campaigns)) {
            Task {
                await store.refresh(env.api)
                syncDailyLimit()
            }
        }
        // Leaving normally sends the last limit tapped instead of dropping it.
        .onDisappear { flushDailyLimit() }
        // A role or grant change: nothing chosen before goes out under the new access.
        .onChange(of: env.session.shellIdentity) {
            askedToggle = nil
            shareRequest = nil
            askedDelete = nil
            if let page = linkedPage, !linkedAllowed(page) { linkedPage = nil }
            if env.session.workspaceOwner != store.owner {
                limitSaveTask?.cancel()
                pendingLimit = nil
                store.bind(env.session.workspaceOwner)
            } else if !access.editCampaign {
                limitSaveTask?.cancel()
                pendingLimit = nil
                syncDailyLimit()
            }
            // Numbers read under the old access are dropped and read again under the new.
            Task { await overviewStore.load(env.api, campaignID: campaign.id, session: env.session) }
        }
        .onChange(of: env.realtime.pulse(for: .analytics)) {
            Task { await overviewStore.load(env.api, campaignID: campaign.id, session: env.session) }
        }
        // A preset ends today (UTC), so the figures roll over at UTC midnight and on coming back to the app.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await overviewStore.refreshIfOutdated(env.api, campaignID: campaign.id, session: env.session) }
        }
        .task(id: overviewStore.period.id) {
            while !Task.isCancelled {
                let midnight = CampaignDay.adding(1, to: CampaignDay.today()) ?? .now.addingTimeInterval(3600)
                try? await Task.sleep(for: .seconds(max(1, midnight.timeIntervalSinceNow + 2)))
                guard !Task.isCancelled else { return }
                await overviewStore.refreshIfOutdated(env.api, campaignID: campaign.id, session: env.session)
            }
        }
        // A campaign belongs to one workspace; switching away leaves it.
        .onChange(of: env.session.currentOrgID) {
            overviewStore.forget()
            linkedPage = nil
            leave()
        }
        .onChange(of: dailyLimit) { _, newValue in
            guard newValue != campaign.dailyLimit else { return }
            saveDailyLimitDebounced(newValue)
        }
    }

    // MARK: Hero

    private var hero: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    EyebrowLabel("Campaign")
                    Text(campaign.name)
                        .displayFont(28)
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                    HStack(spacing: 8) {
                        heroStatusPill
                        Text(campaign.scheduleSummary)
                            .font(WFont.meta(11.5))
                            .foregroundStyle(WTheme.inkTertiary)
                            .lineLimit(1)
                    }
                    if let allocation = campaign.allocation {
                        Text(allocation.label)
                            .font(WFont.meta(11.5))
                            .foregroundStyle(WTheme.inkTertiary)
                            .accessibilityLabel("Sender sharing: \(allocation.label)")
                    }
                    if let reason = campaign.holdReason {
                        Text(reason)
                            .font(.system(size: 13))
                            .foregroundStyle(campaign.status == "paused_guardrail" ? WTheme.negative : WTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ResourceViewers(resource: presenceKey)
                }
                Spacer(minLength: 8)
                toggleButton
                    .padding(.top, 18)
            }
            heroStats
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 18)
    }

    private var heroStatusPill: some View {
        let info = campaign.statusInfo
        return HStack(spacing: 6) {
            LiveDot(color: info.tone.color, size: 6, pulsing: info.isLive)
            Text(info.label.prefix(1).uppercased() + info.label.dropFirst())
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(WTheme.ink)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(WTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
    }

    /// How far through its leads the campaign is, split by how each ended.
    @ViewBuilder
    private var heroStats: some View {
        let leads = overviewStore.leads
        if let counts = leads.value, (counts.total ?? 0) > 0 {
            CampaignProgressHero(counts: counts, live: campaign.statusInfo.isLive)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        } else if leads.value != nil {
            Text("No leads yet. Add them from Leads below and progress shows here.")
                .font(.system(size: 14))
                .foregroundStyle(WTheme.inkSecondary)
        } else if let issue = leads.issue {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Lead progress couldn't be read. \(issue)")
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkSecondary)
                Button("Retry") { Task { await overviewStore.retry(env.api, campaignID: campaign.id, session: env.session) } }
                    .font(.system(size: 13, weight: .semibold))
                    .buttonStyle(.borderless)
            }
        }
    }

    private var toggleAction: CampaignToggleAction? {
        if campaign.canPause {
            return CampaignToggleAction(title: "Pause", icon: "pause.fill", isStart: false)
        }
        if campaign.canStart {
            let resuming = campaign.statusBucket == .paused
            return CampaignToggleAction(title: resuming ? "Resume" : "Start", icon: "play.fill", isStart: true)
        }
        return nil
    }

    @ViewBuilder
    private var toggleButton: some View {
        if let action = toggleAction, access.allows(action) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = cooldownRemaining(at: context.date)
                let label = Group {
                    if store.isToggling {
                        ProgressView()
                            .controlSize(.small)
                            .tint(action.isStart ? WTheme.inkInverse : WTheme.ink)
                    } else if remaining > 0 {
                        Label("wait \(remaining)s", systemImage: "clock")
                            .font(WFont.meta(12.5, weight: .medium))
                    } else {
                        Label(action.title, systemImage: action.icon)
                    }
                }
                .labelStyle(ToggleLabelStyle())
                // Start/resume is the primary ink pill; pause is a hairline pill.
                Group {
                    if action.isStart {
                        Button { askToggle(action) } label: { label }
                            .buttonStyle(InkButtonStyle(size: .small))
                    } else {
                        Button { askToggle(action) } label: { label }
                            .buttonStyle(OutlineButtonStyle(size: .small))
                            .opacity(remaining > 0 && !store.isToggling ? 0.6 : 1)
                    }
                }
                .disabled(store.isToggling || store.isDeleting || remaining > 0)
                .accessibilityHint(remaining > 0 ? "Available in \(remaining) seconds; the server waits a minute between status changes." : "")
            }
        }
    }

    /// Server enforces a 60s cooldown between status changes.
    private func cooldownRemaining(at date: Date) -> Int {
        guard let changed = campaign.lastStatusChangeAt else { return 0 }
        return max(0, 60 - Int(date.timeIntervalSince(changed)))
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if closeDetail != nil {
            // Beside the list on a wide window there is no back button, so the detail closes itself.
            ToolbarItem(placement: .topBarLeading) {
                Button { leave() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Close campaign")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    Task {
                        await store.refresh(env.api)
                        syncDailyLimit()
                        await overviewStore.load(env.api, campaignID: campaign.id, session: env.session)
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                if access.readAnalytics {
                    Button { openShare() } label: {
                        Label("Share image", systemImage: "photo")
                    }
                }
                // Client reports cover what an unrestricted reader of analytics can see.
                if access.readAnalytics, !access.restricted {
                    Button { reportOpen = true } label: {
                        Label("Share client report", systemImage: "doc.richtext")
                    }
                }
                if access.delete {
                    Button(role: .destructive) {
                        askedDelete = WorkspaceAsk(campaign.name, message: "Delete \(campaign.name)?", session: env.session)
                    } label: {
                        Label("Delete campaign", systemImage: "trash")
                    }
                    .disabled(store.isDeleting)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Campaign actions")
        }
    }

    /// The performance numbers on screen as a share card, or why they can't be one now.
    private var performanceShare: ShareCardAvailability {
        AnalyticsShareSources.campaign(campaign, store: overviewStore, session: env.session)
    }

    private func openShare() {
        switch performanceShare {
        case let .ready(snapshot): shareRequest = ShareCardRequest(snapshot: snapshot)
        case let .unavailable(reason): shareRefusal = reason
        }
    }

    // MARK: Hub list (flat, full-bleed, no cards)

    private var hubList: some View {
        List {
            if campaign.statusBucket == .draft, access.editCampaign {
                CampaignSetupChecklist(detail: store, steps: stepsStore, senders: sendersStore,
                                       leadCount: overviewStore.leadCounts?.total, openLeads: { showLeads = true })
            }
            AdvisorEntityStrip(store: advisor, kind: .campaign, id: campaign.id, style: .plain)
            performanceSection
            browseSection
            sendingSection
            setupSection
            aboutSection
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
        .refreshable { await refreshHub() }
        .advisorEntityFindings(advisor, kind: .campaign, id: campaign.id)
    }

    /// Pull to refresh, on the main actor where the limit and stores live.
    @MainActor
    private func refreshHub() async {
        await store.refresh(env.api)
        syncDailyLimit()
        await overviewStore.load(env.api, campaignID: campaign.id, session: env.session)
    }

    /// Eyebrow caption as a bare row — never a grouped `Section` header (that
    /// reintroduces the sticky gray band). Whitespace above is the separator.
    private func sectionHeader(_ title: String, top: CGFloat = 20) -> some View {
        EyebrowLabel(title)
            .padding(.horizontal, 20)
            .padding(.top, top)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(WTheme.canvas)
    }

    private func plainRow<Content: View>(
        separator: Visibility = .automatic,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        content()
            .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            .listRowSeparator(separator)
            .listRowSeparatorTint(WTheme.hairline)
            .alignmentGuide(.listRowSeparatorLeading) { _ in Self.rowTextLeading }
            .listRowBackground(WTheme.canvas)
    }

    // MARK: Performance

    @ViewBuilder
    private var performanceSection: some View {
        let section = overviewStore.summary
        // Only the report read for the period on screen; another period's numbers never sit under its label.
        let report = section.value.flatMap { $0.period == overviewStore.period ? $0 : nil }
        let summary = report?.analytics.summary
        if section.allowed {
            plainRow(separator: .hidden) {
                CampaignPeriodHeader(store: overviewStore)
                    .padding(.top, 20)
                    .padding(.bottom, 4)
            }
            plainRow(separator: .hidden) {
                CampaignTrendSection(store: overviewStore, shown: shown)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
                    .reveal(shown, 0)
            }
            if let issue = section.issue {
                plainRow(separator: .hidden) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(summary == nil ? "Numbers couldn't be read. \(issue)" : issue)
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !overviewStore.periodUnconfirmed {
                            Button("Retry") { Task { await overviewStore.retry(env.api, campaignID: campaign.id, session: env.session) } }
                                .font(.system(size: 13, weight: .semibold))
                                .buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            if summary != nil || section.loading {
                plainRow(separator: .hidden) {
                    let bounce = summary?.bounceRate ?? 0
                    let sent = summary?.emailsSent
                    let openOff = Self.trackingOff(tracked: summary?.openTrackedSent, sent: sent)
                    let clickOff = Self.trackingOff(tracked: summary?.clickTrackedSent, sent: sent)
                    VStack(alignment: .leading, spacing: 18) {
                        LazyVGrid(columns: Self.statColumns, alignment: .leading, spacing: 16) {
                            miniStat("Sent", sent.map(Double.init), index: 0)
                            miniStat("Opens", (summary?.uniqueOpens).map(Double.init), index: 1)
                            miniStat("Clicks", (summary?.uniqueClicks).map(Double.init), index: 2)
                            miniStat("Email replies", (summary?.replies).map(Double.init), index: 3)
                            miniStat("External replies", (summary?.externalReplies).map(Double.init), index: 4)
                            miniStat("Total responses", (summary?.totalResponses).map(Double.init), index: 5)
                            miniStat("Positive", (summary?.positiveReplies).map(Double.init), index: 6)
                            miniStat("Interested", (summary?.interestedLeads).map(Double.init), index: 7)
                            miniStat("Bounces", (summary?.bounces).map(Double.init), index: 8)
                            miniStat("Unsubs", (summary?.unsubscribes).map(Double.init), index: 9)
                            miniStat("In queue now", (summary?.emailsPending).map(Double.init), index: 10)
                        }
                        LazyVGrid(columns: Self.statColumns, alignment: .leading, spacing: 16) {
                            miniStat("Open rate", openOff ? nil : summary?.openRate, percent: true, tone: .sky,
                                     placeholder: openOff ? "Not tracked" : "–", index: 11)
                            miniStat("Click rate", clickOff ? nil : summary?.clickRate, percent: true, tone: .indigo,
                                     placeholder: clickOff ? "Not tracked" : "–", index: 12)
                            miniStat("Reply rate", summary?.replyRate, percent: true, tone: .emerald, index: 13)
                            miniStat("Positive rate", summary?.positiveReplyRate, percent: true, tone: .emerald, index: 14)
                            miniStat("Bounce rate", summary?.bounceRate, percent: true, tone: bounce >= 5 ? .rose : (bounce >= 2 ? .amber : nil), index: 15)
                        }
                    }
                    .padding(.vertical, 12)
                    .opacity(summary == nil ? 0.5 : 1)
                }
            }
            if let report, let summary {
                let notes = Self.performanceNotes(summary, allTime: report.period.isAllTime)
                if !notes.isEmpty {
                    plainRow(separator: .hidden) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(notes, id: \.self) { note in
                                Text(note)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .font(.system(size: 12.5))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkTertiary)
                        .padding(.bottom, 8)
                    }
                }
                if let breakdown = summary.replyBreakdown {
                    sectionHeader("Replies by class")
                    plainRow(separator: .hidden) {
                        CampaignReplyClassesView(breakdown: breakdown, replies: summary.replies)
                            .padding(.bottom, 8)
                    }
                }
                sectionHeader("Who engaged, and from where")
                plainRow(separator: .hidden) {
                    CampaignEngagementView(breakdown: report.analytics.engagement, scoped: !report.period.isAllTime)
                        .padding(.bottom, 8)
                }
                if let steps = report.analytics.steps, !steps.isEmpty {
                    sectionHeader("Steps")
                    plainRow(separator: .hidden) {
                        CampaignStepTotalsView(steps: steps)
                            .padding(.bottom, 8)
                    }
                }
                if let social = report.analytics.social {
                    sectionHeader("Social, all time")
                    plainRow(separator: .hidden) {
                        CampaignSocialResultsView(stats: social)
                            .padding(.bottom, 8)
                    }
                }
            }
        } else {
            sectionHeader("Performance")
            plainRow(separator: .hidden) {
                Text("Campaign numbers need the View analytics permission.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .padding(.bottom, 8)
            }
        }
    }

    /// `trackedRate`: an older server sends no tracked count and its rate stands; none of the sends tracked is Not tracked.
    private static func trackingOff(tracked: Int?, sent: Int?) -> Bool {
        guard let tracked, let sent else { return false }
        return tracked == 0 && sent > 0
    }

    /// What the headline numbers leave out or count differently, in the server's own counts.
    private static func performanceNotes(_ summary: CampaignAnalyticsSummary, allTime: Bool) -> [String] {
        var notes: [String] = []
        let sent = summary.emailsSent ?? 0
        if let tracked = summary.openTrackedSent, tracked > 0, tracked < sent {
            notes.append("The open rate is of the \(tracked.formatted()) sends that carried an open pixel.")
        }
        if let tracked = summary.clickTrackedSent, tracked > 0, tracked < sent {
            notes.append("The click rate is of the \(tracked.formatted()) sends that carried tracked links.")
        }
        if sent > 0, summary.openTrackedSent == 0 {
            notes.append("Open tracking was off for every send in this period, so there is no open rate.")
        }
        if sent > 0, summary.clickTrackedSent == 0 {
            notes.append("Link tracking was off for every send in this period, so there is no click rate.")
        }
        if let machine = summary.machineOpens, machine > 0 {
            notes.append("\(WFormat.compact(machine)) of the opens were automated (Apple Mail Privacy and other proxies) and aren't in the open rate.")
        }
        if let machine = summary.machineClicks, machine > 0 {
            notes.append("\(WFormat.compact(machine)) contact\(machine == 1 ? "'s" : "s'") only clicks came from link scanners and aren't counted.")
        }
        let automated = (summary.replyBreakdown?.outOfOffice ?? 0) + (summary.replyBreakdown?.autoReply ?? 0)
        if automated > 0 {
            notes.append("\(WFormat.compact(automated)) automatic repl\(automated == 1 ? "y" : "ies") (out of office, auto-reply) aren't counted as replies.")
        }
        if !allTime {
            notes.append("In queue and the lead counts are the campaign as it is now, whatever the period.")
        }
        return notes
    }

    private static let statColumns = [
        GridItem(.flexible(), alignment: .leading),
        GridItem(.flexible(), alignment: .leading),
        GridItem(.flexible(), alignment: .leading),
    ]

    /// A stat that counts up from zero on arrival, one beat after the last.
    private func miniStat(_ label: String, _ value: Double?, percent: Bool = false, tone: Tone? = nil,
                          placeholder: String = "–", index: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            EyebrowLabel(label)
            Group {
                if let value {
                    CountUpText(value: shown ? value : 0) { current in
                        percent ? String(format: "%.1f%%", current) : WFormat.compact(Int(current.rounded()))
                    }
                } else {
                    // Unknown, or not tracked: said, never a zero.
                    Text(placeholder)
                        .font(.system(size: placeholder.count > 1 ? 15 : 21))
                        .foregroundStyle(WTheme.inkTertiary)
                }
            }
            .font(.system(size: 21, weight: .regular))
            .tracking(-0.7)
            .monospacedDigit()
            .foregroundStyle(tone?.color ?? WTheme.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .animation(.easeOut(duration: 1).delay(0.3 + Double(index) * 0.05), value: shown)
            .animation(.snappy, value: value)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value.map { percent ? String(format: "%.1f percent", $0) : Int($0.rounded()).formatted() }
            ?? (placeholder == "–" ? "unknown" : placeholder))
    }

    // MARK: Browse

    @ViewBuilder
    private var browseSection: some View {
        sectionHeader("Manage")
        if access.readExtras {
            plainRow {
                navRow(icon: "checklist", title: "Review leads", value: nil) {
                    CampaignReviewView(campaignID: campaign.id)
                }
            }
        }
        plainRow {
            navRow(icon: "wrench.and.screwdriver", title: "Campaign tools", value: nil) {
                CampaignToolsView(detail: store)
            }
        }
        if access.readLeads { plainRow {
            // Leads opens the full browser as a cover (its own drawer + filters),
            // not a push, so it gets the same browsing surface as the Contacts tab.
            Button {
                showLeads = true
            } label: {
                HStack(spacing: 12) {
                    rowTile("person.2")
                    Text("Leads")
                        .font(.system(size: 15.5))
                        .foregroundStyle(WTheme.ink)
                    Spacer(minLength: 8)
                    if let value = (overviewStore.leadCounts?.total ?? overviewStore.analytics?.summary?.totalContacts).map(WFormat.compact) {
                        Text(value)
                            .font(WFont.meta(12))
                            .foregroundStyle(WTheme.inkTertiary)
                            .contentTransition(.numericText())
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } }
        plainRow {
            navRow(
                icon: "list.number", title: "Sequence",
                value: stepsStore.hasLoaded ? "\(stepsStore.steps.count) step\(stepsStore.steps.count == 1 ? "" : "s")" : nil
            ) {
                CampaignSequencePage(campaignID: campaign.id, store: stepsStore, detail: store)
            }
        }
        if access.readExtras {
            plainRow {
                navRow(
                    icon: "tray.full", title: "Senders",
                    value: sendersStore.hasLoaded ? WFormat.compact(sendersStore.senders.count) : nil
                ) {
                    CampaignSendersPageView(detail: store, store: sendersStore)
                }
            }
            if campaign.allocation != nil {
                plainRow {
                    navRow(icon: "chart.pie", title: "Shared senders", value: nil) {
                        CampaignAllocationPage(campaign: campaign) { await store.refresh(env.api) }
                    }
                }
            }
            plainRow {
                navRow(icon: "calendar.badge.clock", title: "Sending estimate", value: nil) {
                    CampaignEstimateView(campaign: campaign)
                }
            }
            plainRow {
                navRow(icon: "doc.richtext", title: "Forms", value: nil) {
                    CampaignFormsView(campaignID: campaign.id)
                }
            }
            plainRow {
                navRow(icon: "tray.and.arrow.down", title: "Placement monitor", value: nil) {
                    CampaignPlacementMonitorView(campaignID: campaign.id)
                }
            }
        }
    }

    private func navRow<Destination: View>(
        icon: String,
        title: String,
        value: String?,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 12) {
                rowTile(icon)
                Text(title)
                    .font(.system(size: 15.5))
                    .foregroundStyle(WTheme.ink)
                Spacer(minLength: 8)
                if let value {
                    Text(value)
                        .font(WFont.meta(12))
                        .foregroundStyle(WTheme.inkTertiary)
                        .contentTransition(.numericText())
                }
            }
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
    }

    // MARK: Sending (inline editable)

    @ViewBuilder
    private var sendingSection: some View {
        sectionHeader("Sending")
        plainRow {
            HStack(spacing: 12) {
                rowTile("gauge.with.dots.needle.50percent")
                VStack(alignment: .leading, spacing: 1) {
                    Text("Daily limit")
                        .font(.system(size: 15.5))
                        .foregroundStyle(WTheme.ink)
                    Text(dailyLimit > 100 ? "Above 100 a day per mailbox raises spam risk" : "Emails per mailbox each day")
                        .font(.system(size: 13))
                        .foregroundStyle(dailyLimit > 100 ? WTheme.warning : WTheme.inkSecondary)
                }
                Spacer(minLength: 8)
                stepper
            }
            .padding(.vertical, 9)
        }
        settingToggle(
            "Stop on reply", subtitle: "Pause a lead when they answer",
            icon: "hand.raised",
            value: campaign.stopOnReply ?? true,
            body: { CampaignUpdateBody(stopOnReply: $0) },
            mutate: { c, v in c.stopOnReply = v }
        )
        settingToggle(
            "Open tracking", subtitle: "Count when a lead opens",
            icon: "envelope.open",
            value: campaign.openTracking ?? true,
            body: { CampaignUpdateBody(openTracking: $0) },
            mutate: { c, v in c.openTracking = v }
        )
        settingToggle(
            "Link tracking", subtitle: "Count when a lead clicks",
            icon: "link",
            value: campaign.linkTracking ?? true,
            body: { CampaignUpdateBody(linkTracking: $0) },
            mutate: { c, v in c.linkTracking = v }
        )
    }

    /// Two-disc themed stepper (never the native boxed `Stepper`); clamps to
    /// the server-validated 1...5000 campaign-limit range.
    private var stepper: some View {
        HStack(spacing: 12) {
            stepButton("minus", label: "Decrease daily limit", enabled: canManage && dailyLimit > 1) {
                dailyLimit = max(1, dailyLimit - 1)
            }
            Text("\(dailyLimit)")
                .font(WFont.meta(16, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .frame(minWidth: 32)
                .contentTransition(.numericText())
            stepButton("plus", label: "Increase daily limit", enabled: canManage && dailyLimit < 5000) {
                dailyLimit = min(5000, dailyLimit + 1)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityValue("\(dailyLimit) a day")
    }

    private func stepButton(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(enabled ? WTheme.ink : WTheme.inkTertiary)
                .frame(width: 30, height: 30)
                .background(WTheme.raised, in: Circle())
                .overlay(Circle().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                .opacity(enabled ? 1 : 0.6)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TapScaleStyle())
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    private func settingToggle(
        _ title: String,
        subtitle: String,
        icon: String,
        value: Bool,
        body: @escaping (Bool) -> CampaignUpdateBody,
        mutate: @escaping (inout Campaign, Bool) -> Void
    ) -> some View {
        plainRow {
            Toggle(isOn: Binding(
                get: { value },
                set: { newValue in
                    guard canManage else { return }
                    Task {
                        await store.update(env.api, body: body(newValue)) { mutate(&$0, newValue) }
                    }
                }
            )) {
                HStack(spacing: 12) {
                    rowTile(icon)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 15.5))
                            .foregroundStyle(WTheme.ink)
                        Text(subtitle)
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
            .disabled(!canManage)
            .padding(.vertical, 9)
        }
    }

    /// Neutral hairline tile leading a hub row; color is kept for state.
    private func rowTile(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .regular))
            .foregroundStyle(WTheme.ink)
            .frame(width: 34, height: 34)
            .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
            )
    }

    /// Coalesces stepper taps into one PATCH, scoped at the first tap to the member, workspace and sign-in that chose it.
    private func saveDailyLimitDebounced(_ value: Int) {
        guard canManage else { return }
        limitSaveTask?.cancel()
        let api = env.api
        let known = pendingLimit?.scope
        limitSaveTask = Task {
            let chosen: CampaignWriteScope?
            if let known { chosen = known } else { chosen = await store.writeScope(api) }
            guard !Task.isCancelled, let chosen else { return }
            pendingLimit = (value, chosen)
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            await sendLimit()
        }
    }

    /// Sends the waiting limit now, if one is waiting and it may still be saved.
    private func flushDailyLimit() {
        guard pendingLimit != nil else { return }
        limitSaveTask?.cancel()
        limitSaveTask = nil
        Task { await sendLimit() }
    }

    private func sendLimit() async {
        guard let waiting = pendingLimit else { return }
        pendingLimit = nil
        guard waiting.scope.owner == store.owner, access.editCampaign else { return }
        let value = waiting.value
        await store.update(env.api, body: CampaignUpdateBody(dailyLimit: value), scope: waiting.scope) {
            $0.dailyLimit = value
        }
        syncDailyLimit()
    }

    /// Shows the campaign's limit unless taps are still waiting to be saved.
    private func syncDailyLimit() {
        guard pendingLimit == nil, store.savingCount == 0 else { return }
        dailyLimit = store.campaign.dailyLimit ?? 50
    }

    /// Start opens the launch review; pause stays one quick confirmation.
    private func askToggle(_ action: CampaignToggleAction) {
        guard access.allows(action), !store.isToggling else { return }
        guard action.isStart else {
            askedToggle = WorkspaceAsk(action, message: action.title, session: env.session)
            return
        }
        guard launchRequest == nil, !openingLaunch else { return }
        openingLaunch = true
        Task {
            defer { openingLaunch = false }
            // A limit still waiting for taps to stop is saved first, so the review reads what will run.
            if pendingLimit != nil {
                limitSaveTask?.cancel()
                limitSaveTask = nil
                await sendLimit()
            }
            await store.settle()
            let shown = campaign
            // The status moved while edits landed; the hero now offers what fits it.
            guard shown.canStart else { return }
            guard access.start,
                  let request = await CampaignLaunchRequest.make(shown, api: env.api, session: env.session),
                  request.scope.owner == store.owner else {
                store.actionError = WorkspaceAsk<Void>.outdated
                return
            }
            launchRequest = request
        }
    }

    /// Runs the pause that was confirmed, only where it was asked and while still allowed; a start never runs from here.
    private func confirmToggle(_ ask: WorkspaceAsk<CampaignToggleAction>) {
        askedToggle = nil
        guard !ask.value.isStart else { return }
        guard ask.current(env.session), access.pause else {
            store.actionError = WorkspaceAsk<Void>.outdated
            return
        }
        Task { await store.pause(env.api) }
    }

    private func confirmDelete(_ ask: WorkspaceAsk<String>) {
        askedDelete = nil
        guard ask.current(env.session), access.delete else {
            deleteError = WorkspaceAsk<Void>.outdated
            return
        }
        Task { await deleteCampaign() }
    }

    // MARK: Setup

    @ViewBuilder
    private var setupSection: some View {
        sectionHeader("Setup")
        plainRow {
            navRow(icon: "calendar", title: "Schedule", value: nil) {
                CampaignSchedulePage(store: store)
            }
        }
        plainRow {
            navRow(icon: "gearshape", title: "Settings", value: nil) {
                CampaignSettingsPage(store: store, onDeleted: { leave() })
            }
        }
    }

    // MARK: About

    @ViewBuilder
    private var aboutSection: some View {
        if let description = campaign.description, !description.isEmpty {
            plainRow(separator: .hidden) {
                Text(description)
                    .font(.system(size: 14.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .padding(.top, 18)
            }
        }
        if let created = campaign.createdAt {
            plainRow(separator: .hidden) {
                Text("Created \(created.formatted(date: .abbreviated, time: .omitted)) · Updated \(WFormat.relative(campaign.updatedAt ?? created))")
                    .font(WFont.meta(11))
                    .foregroundStyle(WTheme.inkTertiary)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
            }
        }
    }

    // MARK: Linked sections

    /// Opens what a link named, once, under the same gate as its hub row; otherwise the overview stays with a note.
    private func openLinkedSection() {
        guard let section = opening?.take() else { return }
        let page: LinkedPage
        switch section {
        case .overview: return
        case .leads:
            guard access.readLeads else { return refuseSection("the campaign's leads") }
            showLeads = true
            return
        case .settings: page = .settings
        case .schedule: page = .schedule
        case .steps: page = .steps
        case .review: page = .review
        }
        guard linkedAllowed(page) else { return refuseSection(page == .review ? "lead review" : "this part of the campaign") }
        linkedPage = page
    }

    private func refuseSection(_ what: String) {
        sectionRefusal = "Your access doesn't include \(what), so the campaign's overview is open instead."
    }

    private func linkedAllowed(_ page: LinkedPage) -> Bool {
        switch page {
        case .settings, .schedule: access.view
        case .steps: access.readSteps
        case .review: access.readExtras
        }
    }

    @ViewBuilder
    private func linkedDestination(_ page: LinkedPage) -> some View {
        switch page {
        case .settings: CampaignSettingsPage(store: store, onDeleted: { leave() })
        case .schedule: CampaignSchedulePage(store: store)
        case .steps: CampaignSequencePage(campaignID: campaign.id, store: stepsStore, detail: store)
        case .review: CampaignReviewView(campaignID: campaign.id)
        }
    }

    /// Back to the list: pops the stack, or empties the detail column beside it.
    private func leave() {
        if let closeDetail { closeDetail() } else { dismiss() }
    }

    private func deleteCampaign() async {
        do {
            try await store.delete(env.api)
            leave()
        } catch CampaignActionError.notFound(let message) {
            deleteError = message
            leave()
        } catch is CancellationError {
        } catch RequestScopeError.signedOut {
        } catch {
            deleteError = error.localizedDescription
        }
    }
}

/// Compact icon + title for the hero's start/pause pill.
private struct ToggleLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
                .font(.system(size: 11, weight: .semibold))
            configuration.title
        }
    }
}

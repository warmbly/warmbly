import Combine
import SwiftUI

/// Campaigns tab root, matching the unibox browser: a compact search-pill
/// header with a hamburger that slides in the navigation drawer (status
/// scopes + folders with counts), a dense full-width hairline list, and
/// server-side filtering so every scope has correct totals and infinite
/// scroll. Rows carry their own tools (start/pause + delete swipes, context
/// menu) and live signals (pulsing status dot, teammate presence dot).
struct CampaignsRootView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var store = CampaignsStore()
    @State private var path: [Campaign] = []
    @State private var sidebarOpen = false
    /// What the detail column shows when the list and detail sit side by side.
    @State private var openCampaign: Campaign?
    @State private var layout = SplitMetrics.stacked
    @State private var showCreate = false
    /// The delete the member was asked to confirm, with who and where it was asked.
    @State private var pendingDelete: WorkspaceAsk<Campaign>?
    /// The pause the member was asked to confirm from a row; starts open the launch review instead.
    @State private var pendingToggle: WorkspaceAsk<CampaignRowToggle>?
    /// The start being reviewed from a row, fixed to that campaign, member, workspace and sign-in.
    @State private var launchRequest: CampaignLaunchRequest?
    @State private var openingLaunch = false
    @State private var deleteError: String?
    @State private var rowsShown = false
    @FocusState private var searchFocused: Bool
    @Environment(\.scenePhase) private var scenePhase
    /// The page's one Advisor read, shared by the summary line and the row flags.
    @State private var advisor = AdvisorSurfaceFindings()
    @State private var advisorRevision = 0
    /// Whether the list is on screen, so the realtime fallback never reads for a hidden tab.
    @State private var listOnScreen = false

    private static let sidebarWidth: CGFloat = 300

    @State private var selection = CampaignSelection()
    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    /// Creating and deleting are outside a restricted member's scope; starting and pausing are not.
    private var canManage: Bool { access.create }
    private var canBulk: Bool { access.bulkStart || access.bulkPause || access.bulkDelete }

    private var pulseKey: Int {
        env.realtime.pulse(for: .campaigns) &+ env.realtime.pulse(for: .analytics)
    }

    /// The member's campaign folders (session), in position order.
    private var drawerFolders: [UserGroup] {
        (env.session.user?.folders ?? []).sorted { ($0.position ?? 0) < ($1.position ?? 0) }
    }

    var body: some View {
        ListDetailShell(
            path: $path,
            openItem: $openCampaign,
            sidebarOpen: $sidebarOpen,
            layout: $layout,
            sidebarWidth: Self.sidebarWidth,
            drawerRadius: 26,
            dimOpacity: 0.28,
            placeholder: DetailPlaceholder(
                title: "No campaign open",
                message: "Pick a campaign to see its progress, leads and schedule here.",
                symbol: "paperplane"
            )
        ) {
            mainPane
                .toolbar(.hidden, for: .navigationBar)
                .tabBarHidden(sidebarOpen)
                .navigationDestination(for: Campaign.self) { campaign in
                    CampaignDetailView(campaign: campaign)
                        .id(campaign.id)
                }
        } drawer: { topInset, revealed in
            sidebar(topInset: topInset, revealed: revealed)
        } detail: { campaign in
            // Its store is made once per view, so another campaign gets a fresh one rather than the last one's state.
            CampaignDetailView(campaign: campaign)
                .id(campaign.id)
        }
        .sheet(item: $launchRequest) { request in
            CampaignLaunchSheet(request: request) { attempt in
                await store.start(env.api, scope: request.scope, attempt: attempt)
            }
        }
        .fullScreenCover(isPresented: $showCreate) {
            CampaignCreateFlow(store: store) { campaign in
                open(campaign)
            }
        }
        .confirmationDialog(
            "Delete campaign?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { ask in
            Button("Delete \(ask.value.name)", role: .destructive) {
                pendingDelete = nil
                confirmDelete(ask)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Leads stay in your contacts. This can't be undone.")
        }
        .confirmationDialog(
            pendingToggle.map { "\($0.value.action.title) \($0.value.campaign.name)?" } ?? "",
            isPresented: Binding(
                get: { pendingToggle != nil },
                set: { if !$0 { pendingToggle = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingToggle
        ) { ask in
            Button(ask.value.action.title) {
                pendingToggle = nil
                confirmToggle(ask)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Sending stops until you start it again.")
        }
        .alert("Couldn't delete campaign", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
        .alert("Couldn't update campaign", isPresented: Binding(
            get: { store.actionError != nil },
            set: { if !$0 { store.actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.actionError ?? "")
        }
        .task(id: store.query) {
            // First run loads immediately; subsequent runs debounce typing.
            if store.hasLoaded {
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled else { return }
            selection.end()
            await store.load(env.api, session: env.session)
        }
        .onChange(of: store.scope) {
            selection.end()
            Task { await store.load(env.api, session: env.session) }
        }
        .onChange(of: pulseKey) {
            Task { await reloadKeepingSelection() }
        }
        // Another member, workspace, role or grant: nothing read or chosen before carries over.
        .onChange(of: env.session.shellIdentity) {
            selection.end()
            pendingDelete = nil
            pendingToggle = nil
            store.forget()
            Task { await store.load(env.api, session: env.session) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in
            Task { await reloadKeepingSelection() }
        }
        // A folder that was deleted or is no longer visible is not left selected; a rename relabels it.
        .onChange(of: drawerFolders.map { "\($0.id)|\($0.name ?? "")" }) {
            guard env.session.user != nil, case let .folder(id, label) = store.scope else { return }
            if let folder = drawerFolders.first(where: { $0.id == id }) {
                let name = folder.name ?? "Folder"
                if name != label { store.scope = .folder(id: id, label: name) }
            } else {
                store.scope = .all
            }
        }
        .advisorSurfaceFindings(advisor, surface: .campaigns, revision: advisorRevision)
        // While the socket is down nothing tells the list it changed, so it is read again slowly (the web's 60 s).
        .task(id: fallbackKey) { await realtimeFallback() }
        .modifier(CampaignBulkModifier(selection: selection,
                                       names: Dictionary(store.campaigns.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }),
                                       reload: { await reloadKeepingSelection() }))
        .sensoryFeedback(.impact(weight: .light), trigger: sidebarOpen)
        .sensoryFeedback(.selection, trigger: store.scope)
    }

    // MARK: Main pane

    private var mainPane: some View {
        VStack(spacing: 0) {
            searchBar
            scopeCaption
            if access.view {
                AdvisorSurfaceBar(store: advisor, surface: .campaigns, noun: "campaign", nounPlural: "campaigns") {
                    advisorRevision += 1
                }
            }
            list
        }
        .onAppear { listOnScreen = true }
        .onDisappear { listOnScreen = false }
        .overlay(alignment: .bottom) {
            if selection.active {
                CampaignBulkBar(selection: selection, access: access)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        #if DEBUG
        // Scripted debug runs can open the drawer (WARMBLY_DEBUG_DRAWER=1).
        .onAppear {
            if ProcessInfo.processInfo.environment["WARMBLY_DEBUG_DRAWER"] != nil { openSidebar() }
        }
        // WARMBLY_DEBUG_CAMPAIGN opens the campaign whose name contains it.
        .onChange(of: store.hasLoaded) { _, loaded in
            guard loaded, path.isEmpty, openCampaign == nil, let match = ProcessInfo.processInfo.environment["WARMBLY_DEBUG_CAMPAIGN"],
                  let campaign = store.campaigns.first(where: { $0.name.localizedCaseInsensitiveContains(match) }) ?? store.campaigns.first
            else { return }
            open(campaign)
        }
        #endif
        .background(WTheme.canvas)
        .simultaneousGesture(
            DragGesture(minimumDistance: 25)
                .onEnded { value in
                    // Gmail's edge swipe: open the drawer from the left edge.
                    if !sidebarOpen, value.startLocation.x < 44, value.translation.width > 70 {
                        openSidebar()
                    }
                }
        )
    }

    // MARK: Header

    private var searchBar: some View {
        @Bindable var store = store
        return GlassHeaderBar(
            title: store.scope.title,
            subtitle: subtitle,
            query: $store.query,
            searchPrompt: "Search campaigns",
            searchFocused: $searchFocused,
            menuLabel: "Open campaigns menu",
            onMenu: openSidebar
        ) {
            if canManage {
                HeaderPrimaryButton(symbol: "plus", label: "New campaign") { showCreate = true }
            }
        }
    }

    /// "2 campaigns · 1 sending", the live count in green.
    private var subtitle: Text? {
        guard let count = store.totalCount else { return nil }
        let total = Text("\(WFormat.compact(count)) campaign\(count == 1 ? "" : "s")")
        guard store.scope == .all, store.runningCount > 0 else { return total }
        let sending = Text("\(WFormat.compact(store.runningCount)) sending").foregroundStyle(WTheme.positive).fontWeight(.semibold)
        return Text("\(total)  ·  \(sending)")
    }

    @ViewBuilder
    private var scopeCaption: some View {
        if store.isSearching, store.hasLoaded {
            SearchResultsLine(count: store.totalCount ?? store.campaigns.count)
        }
        if store.hasLoaded, let error = store.errorMessage, !store.campaigns.isEmpty {
            captionLine("Couldn't refresh: \(error) Pull down to try again.", symbol: "exclamationmark.triangle", tone: WTheme.warning)
        }
        if store.sortCoversLoadedOnly, !store.campaigns.isEmpty {
            captionLine("\(store.sort.title) within the \(store.campaigns.count) loaded. Scroll to load more.", symbol: "arrow.up.arrow.down", tone: WTheme.inkTertiary)
        }
    }

    private func captionLine(_ text: String, symbol: String, tone: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 12.5))
            .foregroundStyle(tone)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        if !store.hasLoaded, store.errorMessage == nil {
            ScrollView { SkeletonRows(rows: 10) }
        } else if let error = store.errorMessage, store.campaigns.isEmpty {
            ErrorStateView(title: "Couldn't load campaigns", message: error) {
                await store.load(env.api, session: env.session)
            }
        } else if store.campaigns.isEmpty {
            emptyState
        } else {
            List {
                ForEach(Array(store.sortedCampaigns.enumerated()), id: \.element.id) { index, campaign in
                    row(campaign)
                        .reveal(rowsShown, min(index, 8))
                }
                if store.hasMore, let error = store.moreError {
                    Button {
                        Task { await store.loadMore(env.api, session: env.session) }
                    } label: {
                        VStack(spacing: 4) {
                            Label("Couldn't load more. Tap to retry.", systemImage: "arrow.clockwise")
                                .font(.system(size: 14, weight: .medium))
                            Text(error)
                                .font(.system(size: 12))
                                .foregroundStyle(WTheme.inkTertiary)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WTheme.accent)
                    .listRowSeparator(.hidden)
                    .listRowBackground(WTheme.canvas)
                } else if store.hasMore {
                    HStack(spacing: 8) {
                        Spacer()
                        ProgressView().controlSize(.small)
                        Text("Loading more")
                            .font(WFont.meta(11.5))
                            .foregroundStyle(WTheme.inkTertiary)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .listRowSeparator(.hidden)
                    .listRowBackground(WTheme.canvas)
                    .onAppear {
                        Task { await store.loadMore(env.api, session: env.session) }
                    }
                } else {
                    endMarker
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .onAppear { rowsShown = true }
            .refreshable { await pulled() }
        }
    }

    /// Pull to refresh: the list and the page's Advisor read, once each.
    private func pulled() async {
        advisorRevision += 1
        await store.load(env.api, session: env.session)
    }

    /// End-of-list marker: the exact total for this scope/search.
    private var endMarker: some View {
        let count = store.totalCount ?? store.campaigns.count
        return HStack {
            Spacer()
            Text("\(count) campaign\(count == 1 ? "" : "s")")
                .font(.system(size: 13))
                .monospacedDigit()
                .foregroundStyle(WTheme.inkTertiary)
            Spacer()
        }
        .padding(.top, 14)
        .padding(.bottom, 90)
        .listRowSeparator(.hidden)
        .listRowBackground(WTheme.canvas)
    }

    @ViewBuilder
    private var emptyState: some View {
        if store.isSearching {
            EmptyStateView(title: "No matching campaigns", message: "Try a different search.", symbol: "magnifyingglass")
        } else {
            switch store.scope {
            case .running:
                EmptyStateView(title: "Nothing is sending", message: "Start a campaign and it shows up here.", symbol: "paperplane")
            case .paused:
                EmptyStateView(title: "Nothing paused", message: "Paused campaigns show up here.", symbol: "pause")
            case .draft:
                EmptyStateView(title: "No drafts", message: "Campaigns that haven't started yet show up here.", symbol: "doc.text")
            case .finished:
                EmptyStateView(title: "Nothing finished yet", message: "Completed campaigns show up here.", symbol: "checkmark")
            case .folder:
                EmptyStateView(title: "Folder is empty", message: "Choose this folder in a campaign’s settings.", symbol: "folder")
            case .all:
                if canManage {
                    EmptyStateView(
                        title: "No campaigns yet",
                        message: "Create a campaign, then add steps, senders and leads.",
                        symbol: "paperplane",
                        ctaTitle: "New campaign"
                    ) {
                        showCreate = true
                    }
                } else {
                    EmptyStateView(
                        title: "No campaigns yet",
                        message: "Campaigns your team creates will show up here.",
                        symbol: "paperplane"
                    )
                }
            }
        }
    }

    // MARK: Row

    private func row(_ campaign: Campaign) -> some View {
        Button {
            if selection.active { selection.toggle(campaign.id) } else { open(campaign) }
        } label: {
            HStack(spacing: 10) {
                if selection.active {
                    Image(systemName: selection.contains(campaign.id) ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundStyle(selection.contains(campaign.id) ? WTheme.accent : WTheme.inkTertiary)
                        .accessibilityHidden(true)
                }
                rowLabel(campaign)
            }
        }
        .accessibilityAddTraits(selection.contains(campaign.id) ? .isSelected : [])
        .buttonStyle(TapScaleStyle())
        .listRowBackground(isOpen(campaign) ? WTheme.accentSoft : WTheme.canvas)
        .listRowSeparatorTint(WTheme.hairline)
        .listRowInsets(EdgeInsets(top: 4, leading: 18, bottom: 4, trailing: 18))
        .onAppear { store.rowAppeared(campaign.id, api: env.api) }
        .onDisappear { store.rowDisappeared(campaign.id) }
        .contextMenu {
            if canBulk, !selection.active {
                Button { selection.begin(with: campaign.id) } label: { Label("Select", systemImage: "checkmark.circle") }
            }
            if let action = quickAction(campaign), access.allows(action) {
                Button {
                    askToggle(campaign, action)
                } label: {
                    Label(action.title, systemImage: action.icon)
                }
                .disabled(store.busy.contains(campaign.id))
            }
            if canManage {
                Button(role: .destructive) {
                    askDelete(campaign)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if let action = quickAction(campaign), access.allows(action), !store.busy.contains(campaign.id) {
                Button {
                    askToggle(campaign, action)
                } label: {
                    Label(action.title, systemImage: action.icon)
                }
                .tint(action.isStart ? WTheme.positive : WTheme.warning)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canManage, !store.busy.contains(campaign.id) {
                Button(role: .destructive) {
                    askDelete(campaign)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    private func quickAction(_ campaign: Campaign) -> CampaignToggleAction? {
        if campaign.canPause {
            return CampaignToggleAction(title: "Pause", icon: "pause.fill", isStart: false)
        }
        if campaign.canStart {
            let resuming = campaign.statusBucket == .paused
            return CampaignToggleAction(title: resuming ? "Resume" : "Start", icon: "play.fill", isStart: true)
        }
        return nil
    }

    /// Name and status, how far through its leads it is, then results.
    private func rowLabel(_ campaign: Campaign) -> some View {
        let info = campaign.statusInfo
        let viewers = env.realtime.presence.viewers(of: "campaign:\(campaign.id)", excluding: env.session.user?.id)
        let stats = store.rowStats[campaign.id]
        let leads = store.progress[campaign.id]
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text(campaign.name)
                    .font(.system(size: 16.5, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                if !viewers.isEmpty {
                    Circle()
                        .fill(viewers.contains { $0.primary?.action == "editing" } ? WTheme.presenceEditing : WTheme.presenceViewing)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("A teammate is here")
                }
                Spacer(minLength: 6)
                AdvisorRowFlag(store: advisor, surface: .campaigns, id: campaign.id)
                statusCapsule(info)
            }
            // Late-arriving data swaps a line: the old one leaves at once so
            // the two never overlap mid-fade.
            if let leads, let progress = leads.progress {
                progressBlock(progress, leads: leads, info: info)
                    .transition(Self.swap)
            } else if campaign.description?.isEmpty == false {
                Text(campaign.description ?? "")
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
                    .transition(Self.swap)
            }
            Group {
                if let stats, stats.sent > 0 {
                    resultsLine(stats)
                        .transition(Self.swap)
                } else {
                    // Only what was read is said; an unknown count is left out, never shown as zero.
                    HStack(spacing: 6) {
                        if let leads, (leads.total ?? 0) == 0 {
                            Text("No leads yet")
                            Text("·")
                        } else if let stats, stats.sent == 0 {
                            Text("No sends yet")
                            Text("·")
                        }
                        Text(["\(campaign.dailyLimit ?? 50) a day", campaign.allocation?.label].compactMap { $0 }.joined(separator: " · "))
                    }
                    .transition(Self.swap)
                }
            }
            .font(.system(size: 13))
            .monospacedDigit()
            .foregroundStyle(WTheme.inkSecondary)
            .lineLimit(1)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private static let swap = AnyTransition.asymmetric(insertion: .opacity, removal: .identity)

    private func statusCapsule(_ info: CampaignStatusInfo) -> some View {
        HStack(spacing: 5) {
            if info.isLive {
                LiveDot(color: info.tone.color, size: 6)
            }
            Text(info.label.prefix(1).uppercased() + info.label.dropFirst())
                .font(.system(size: 12.5, weight: .semibold))
        }
        .foregroundStyle(info.tone.color)
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(info.tone.color.opacity(0.12), in: Capsule())
    }

    /// "120 sent · 31.0% opened · 4.2% replied"; an open rate with no tracked sends reads "opens not tracked".
    private func resultsLine(_ stats: CampaignRowStats) -> some View {
        let sent = Text(WFormat.compact(stats.sent)).foregroundStyle(WTheme.ink).fontWeight(.semibold)
        let opened: Text = stats.openRate.map { rate in
            let value = Text(CampaignInsightFormat.rate(rate)).foregroundStyle(WTheme.special).fontWeight(.semibold)
            return stats.partiallyTracked ? Text("\(value) of tracked opened") : Text("\(value) opened")
        } ?? Text("opens not tracked")
        let replied: Text = stats.replyRate.map { rate in
            Text("\(Text(CampaignInsightFormat.rate(rate)).foregroundStyle(WTheme.positive).fontWeight(.semibold)) replied")
        } ?? Text("replies unknown")
        return HStack(spacing: 6) {
            Text("\(sent) sent")
            Text("·")
            opened
            Text("·")
            replied
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(resultsSpoken(stats))
    }

    private func resultsSpoken(_ stats: CampaignRowStats) -> String {
        var parts = ["\(stats.sent.formatted()) sent"]
        if let open = stats.openRate {
            if stats.partiallyTracked, let tracked = stats.openTracked {
                parts.append("\(CampaignInsightFormat.rate(open)) opened, of \(tracked.formatted()) tracked sends")
            } else {
                parts.append("\(CampaignInsightFormat.rate(open)) opened")
            }
        } else {
            parts.append("opens not tracked")
        }
        parts.append(stats.replyRate.map { "\(CampaignInsightFormat.rate($0)) replied" } ?? "reply rate unknown")
        return parts.joined(separator: ", ")
    }

    /// "72% done" with a bar in the status tone and the lead count behind it.
    private func progressBlock(_ progress: Double, leads: CampaignLeadCounts, info: CampaignStatusInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                CampaignPercentText(progress: progress)
                Spacer(minLength: 6)
                Text("\(WFormat.compact(leads.finished)) of \(WFormat.compact(leads.total ?? 0)) leads")
                    .font(.system(size: 12.5))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkTertiary)
            }
            CampaignProgressBar(progress: progress, tone: info.tone.color, live: info.isLive)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Drawer

    private func sidebar(topInset: CGFloat, revealed: Bool) -> some View {
        CampaignsSidebar(
            store: store,
            folders: drawerFolders,
            selection: store.scope,
            topInset: topInset,
            revealed: revealed
        ) { scope in
            withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { store.scope = scope }
            // Let the highlight capsule slide to the tapped row before closing.
            Task {
                try? await Task.sleep(for: .milliseconds(280))
                closeSidebar()
            }
        }
    }

    /// Pushes on a narrow window, fills the detail column on a wide one.
    private func open(_ campaign: Campaign) {
        if layout.showsDetail {
            openCampaign = campaign
        } else {
            path.append(campaign)
        }
    }

    private func isOpen(_ campaign: Campaign) -> Bool {
        layout.showsDetail && openCampaign?.id == campaign.id
    }

    private func openSidebar() {
        guard !layout.pinsSidebar else { return }
        searchFocused = false
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { sidebarOpen = true }
    }

    private func closeSidebar() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            sidebarOpen = false
        }
    }

    // MARK: Row actions

    /// Start opens the launch review for that one campaign; pause stays one quick confirmation.
    private func askToggle(_ campaign: Campaign, _ action: CampaignToggleAction) {
        guard access.allows(action), !store.busy.contains(campaign.id) else { return }
        if action.isStart {
            guard launchRequest == nil, !openingLaunch else { return }
            openingLaunch = true
            Task {
                defer { openingLaunch = false }
                guard let request = await CampaignLaunchRequest.make(campaign, api: env.api, session: env.session) else {
                    store.actionError = WorkspaceAsk<Void>.outdated
                    return
                }
                launchRequest = request
            }
            return
        }
        pendingToggle = WorkspaceAsk(CampaignRowToggle(campaign: campaign, action: action),
                                     message: "\(action.title) \(campaign.name)?", session: env.session)
    }

    private func askDelete(_ campaign: Campaign) {
        guard canManage, !store.busy.contains(campaign.id) else { return }
        pendingDelete = WorkspaceAsk(campaign, message: "Delete \(campaign.name)?", session: env.session)
    }

    /// Runs the pause that was confirmed, for that campaign and only where it was asked; a start never runs from here.
    private func confirmToggle(_ ask: WorkspaceAsk<CampaignRowToggle>) {
        guard !ask.value.action.isStart else { return }
        guard ask.current(env.session), access.pause else {
            store.actionError = WorkspaceAsk<Void>.outdated
            return
        }
        let owner = env.session.workspaceOwner
        Task { await store.pause(env.api, campaign: ask.value.campaign, owner: owner) }
    }

    private func confirmDelete(_ ask: WorkspaceAsk<Campaign>) {
        guard ask.current(env.session), canManage else {
            deleteError = WorkspaceAsk<Void>.outdated
            return
        }
        let campaign = ask.value
        let owner = env.session.workspaceOwner
        Task {
            do {
                try await store.delete(env.api, campaign: campaign, owner: owner)
                closeDeleted(campaign.id)
            } catch CampaignActionError.notFound(let message) {
                closeDeleted(campaign.id)
                deleteError = message
            } catch is CancellationError {
            } catch RequestScopeError.signedOut {
            } catch {
                // The answer did not come back: it may or may not have been deleted, so the list is read again.
                deleteError = error.localizedDescription
                await store.load(env.api, session: env.session)
            }
        }
    }

    private func closeDeleted(_ id: String) {
        path.removeAll { $0.id == id }
        if openCampaign?.id == id { openCampaign = nil }
        selection.drop([id])
    }

    // MARK: Realtime fallback

    private struct FallbackKey: Equatable {
        let wanted: Bool
        let shell: String
    }

    /// Wanted only for a foreground, visible list the member may read, while the socket isn't connected.
    private var fallbackKey: FallbackKey {
        FallbackKey(wanted: env.realtime.connectionState != .connected && scenePhase == .active && listOnScreen
                        && access.view && env.session.workspaceOwner != nil,
                    shell: env.session.shellIdentity)
    }

    private func realtimeFallback() async {
        guard fallbackKey.wanted else { return }
        let started = fallbackKey
        var failures = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled, fallbackKey == started else { return }
            // A read already running, or a sheet or confirmation open over the list, covers or skips this tick.
            guard store.hasLoaded, !store.isLoading, !store.isLoadingMore, !showCreate, launchRequest == nil,
                  pendingDelete == nil, pendingToggle == nil else { continue }
            await reloadKeepingSelection()
            guard !Task.isCancelled else { return }
            if store.errorMessage == nil {
                failures = 0
            } else {
                failures += 1
                // Stops after repeated failures; the next reconnect, return to the app or tab starts it again.
                if failures >= 3 { return }
            }
        }
    }

    /// A refresh on the same list keeps the selection, minus campaigns that left it.
    private func reloadKeepingSelection() async {
        await store.load(env.api, session: env.session)
        if selection.active { selection.keep(Set(store.campaigns.map(\.id))) }
    }
}

/// A pause chosen on a list row, kept exactly as it was confirmed.
struct CampaignRowToggle {
    let campaign: Campaign
    let action: CampaignToggleAction
}

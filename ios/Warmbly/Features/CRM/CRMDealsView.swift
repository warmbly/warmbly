import Combine
import SwiftUI
import UIKit

/// Deals browser presented as a full-screen cover from the More hub, copying
/// the campaign leads browser: its own NavigationStack, a slide-in drawer (sky
/// hero + status scopes + the member's pipelines with a sliding capsule and
/// edge-swipe), a search pill with hamburger + presence + circular close, a
/// tracked-uppercase scope caption, and deals grouped by stage under eyebrow
/// captions in a dense hairline list. Stage-move + edit stay gated behind
/// manageContacts. Reloads on the .crm realtime pulse. A pane at least
/// SplitMetrics.detailMinContentWidth wide shows CRMDealsBoard instead.

/// Drawer scopes mapping onto the store's statusFilter.
enum CRMDealScope: String, CaseIterable, Identifiable {
    case all, open, won, lost

    var id: String { rawValue }

    /// The store's statusFilter value for this scope.
    var status: String? { self == .all ? nil : rawValue }

    init(status: String?) {
        self = status.flatMap(CRMDealScope.init(rawValue:)) ?? .all
    }

    var title: String {
        switch self {
        case .all: "All deals"
        case .open: "Open"
        case .won: "Won"
        case .lost: "Lost"
        }
    }

    var shortTitle: String { self == .all ? "All" : title }

    var icon: String {
        switch self {
        case .all: "tray.full.fill"
        case .open: "circle.lefthalf.filled"
        case .won: "checkmark.seal.fill"
        case .lost: "xmark.seal.fill"
        }
    }
}

struct CRMDealsView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        // A workspace switch starts the board over instead of showing the last one's deals.
        CRMDealsBrowser().id(env.session.currentOrgID ?? "")
    }
}

private struct CRMDealsBrowser: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var store = CRMDealsStore()
    @State private var editing: CRMDeal?
    @State private var opened: CRMDeal?
    @State private var creating = false
    @State private var action = WorkspaceAction()
    @State private var sidebarOpen = false
    @State private var shown = false
    @State private var celebrate = 0
    @State private var paneWidth: CGFloat = 0
    @FocusState private var searchFocused: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var dealsRoom: LiveRoom?
    @State private var pipelinesRoom: LiveRoom?
    @State private var peerDrags = LiveDragMarks()
    @State private var refreshGate = LiveRefreshGate()
    /// The deal this member is dragging, the room it was announced on, and the fallback that ends a cancelled drag.
    @State private var localDrag: (id: String, room: LiveRoom, watchdog: Task<Void, Never>)?

    private var canWrite: Bool { env.session.canAct(.manageContacts) }
    private var isSearching: Bool { !store.query.trimmingCharacters(in: .whitespaces).isEmpty }
    private var scope: CRMDealScope { CRMDealScope(status: store.statusFilter) }
    /// Measured on the page itself, so a hidden iPad sidebar widens it into a board too.
    private var isBoard: Bool { paneWidth >= SplitMetrics.detailMinContentWidth }

    var body: some View {
        NavigationStack {
            CRMBrowserShell(sidebarOpen: $sidebarOpen) {
                mainPane
            } drawer: { topInset in
                CRMDealsSidebar(
                    store: store,
                    topInset: topInset,
                    revealed: sidebarOpen,
                    onSelectStatus: { selectStatus($0) },
                    onSelectPipeline: { selectPipeline($0) }
                )
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: $editing) { deal in
                CRMDealEditSheet(store: store, deal: deal)
            }
            .navigationDestination(item: $opened) { deal in
                CRMRecordDetails(kind: .deals, id: deal.id)
            }
        }
        .sheet(isPresented: $creating) {
            NavigationStack {
                CRMRecordEditor(kind: .deals, defaults: newDealDefaults) { Task { await store.load(env.api) } }
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { creating = false } } }
            }
        }
        .workspaceAction(action)
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in
            Task { await store.load(env.api) }
        }
        .task(id: store.query) {
            if store.hasLoaded {
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled else { return }
            await store.load(env.api)
        }
        .onChange(of: store.statusFilter) {
            Task { await store.load(env.api) }
        }
        .onChange(of: store.pipelineID) {
            Task { await store.load(env.api) }
        }
        .onChange(of: env.realtime.pulse(for: .crm)) { refresh() }
        // A teammate's move or stage edit refetches this board ahead of the audit; nothing is taken from the hint itself.
        .livePatches(LiveCRMPatch.deals(store.pipelineID), room: $dealsRoom) { patch in
            if peerDrags.apply(patch) { return }
            if patch.text("kind") == "deal_move" { refresh() }
        }
        .livePatches(LiveCRMPatch.pipelines, room: $pipelinesRoom) { _ in refresh() }
        .onChange(of: dealsRoom.map { ObjectIdentifier($0) }) { _, _ in
            peerDrags.clear()
            endDrag()
        }
        .onChange(of: LiveEligibility.scopeKey(env.realtime)) { _, _ in
            peerDrags.clear()
            endDrag()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { peerDrags.clear(); endDrag() }
        }
        .task(id: peerDrags.isEmpty) {
            while !peerDrags.isEmpty, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                peerDrags.prune()
            }
        }
        .onDisappear {
            endDrag()
            refreshGate.cancel()
        }
        .sensoryFeedback(.selection, trigger: store.statusFilter)
        .sensoryFeedback(.selection, trigger: store.pipelineID)
    }

    // MARK: Drawer plumbing

    private func openSidebar() {
        withAnimation(CRMBrowser.spring) { sidebarOpen = true }
    }

    private func selectStatus(_ status: String?, close: Bool = true) {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { store.statusFilter = status }
        if close { closeSidebarSoon() }
    }

    private func selectPipeline(_ id: String) {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { store.pipelineID = id }
        closeSidebarSoon()
    }

    private func closeSidebarSoon() {
        Task {
            try? await Task.sleep(for: .milliseconds(280))
            withAnimation(CRMBrowser.spring) { sidebarOpen = false }
        }
    }

    // MARK: Main pane

    private var mainPane: some View {
        @Bindable var store = store
        return VStack(spacing: 0) {
            GlassHeaderBar(
                title: "Deals",
                subtitle: Text(store.selectedPipeline?.name ?? "Pipeline"),
                query: $store.query,
                searchPrompt: "Search deals",
                searchFocused: $searchFocused,
                menuLabel: "Open deals menu",
                onMenu: openSidebar
            ) {
                if canWrite, !(store.settings?.needsReconnect ?? false) {
                    HeaderPrimaryButton(symbol: "plus", label: "New deal") { creating = true }
                }
                CoverCloseButton(label: "Close deals") { dismiss() }
            }
            list
        }
        .background(GroupedSurface.page)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
        .overlay { ConfettiBurst(trigger: celebrate) }
        .sensoryFeedback(.success, trigger: celebrate)
    }

    // MARK: Pipeline card

    private var currency: String? { store.displayCurrency }

    private var pipelineCard: some View {
        let summary = store.summary
        let openValue = summary?.openValue ?? 0
        let openCount = summary?.openCount ?? 0
        let won = summary?.wonCount ?? 0
        let lost = summary?.lostCount ?? 0
        let values = store.openStageValues
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Open pipeline")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WTheme.inkSecondary)
                    CountUpText(value: shown ? openValue : 0, format: { CRMFormat.compactCurrency($0.rounded(), code: currency) })
                        .font(.system(size: 38, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.ink)
                        .animation(.easeOut(duration: 1.1), value: shown)
                        .animation(.snappy, value: openValue)
                    Text("\(openCount) open \(openCount == 1 ? "deal" : "deals")  ·  \(CRMFormat.compactCurrency(summary?.wonValue ?? 0, code: currency)) won")
                        .font(.system(size: 13.5))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkTertiary)
                }
                Spacer(minLength: 8)
                if won + lost > 0 {
                    let rate = Double(won) / Double(won + lost)
                    SweepRing(fraction: rate, color: WTheme.positive, shown: shown, lineWidth: 8) {
                        VStack(spacing: -1) {
                            Text("\(Int((rate * 100).rounded()))%")
                                .font(.system(size: 18, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(WTheme.ink)
                            Text("win rate")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(WTheme.inkTertiary)
                        }
                    }
                    .frame(width: 84, height: 84)
                }
            }
            if !values.isEmpty {
                CRMDealsStageBar(values: values, shown: shown)
                VStack(spacing: 9) {
                    ForEach(Array(values.enumerated()), id: \.offset) { _, item in
                        let count = store.deals(inStage: item.0.id).count
                        HStack(spacing: 8) {
                            Circle().fill(CRMHex.color(item.0.color) ?? WTheme.paused).frame(width: 8, height: 8)
                            Text(item.0.name)
                                .font(.system(size: 14))
                                .foregroundStyle(WTheme.inkSecondary)
                                .lineLimit(1)
                            Text("\(count)")
                                .font(.system(size: 13))
                                .monospacedDigit()
                                .foregroundStyle(WTheme.inkTertiary)
                            Spacer(minLength: 4)
                            Text(CRMFormat.compactCurrency(item.1, code: currency))
                                .font(.system(size: 14, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(WTheme.ink)
                        }
                    }
                }
            }
        }
        .coverCard()
    }

    // MARK: Board

    private var board: some View {
        CRMDealsBoard(
            store: store,
            scope: scope,
            isSearching: isSearching,
            canWrite: canWrite,
            shown: shown,
            onSelectScope: { selectStatus($0.status, close: false) },
            onOpen: { opened = $0 },
            onEdit: { editing = $0 },
            onSetStatus: { deal, status in Task { await setStatus(deal, status: status) } },
            onMoveStage: { deal, stageID in Task { await moveStage(deal, to: stageID) } },
            onDrop: { id, target in
                endDrag()
                Task { await drop(id, on: target) }
            },
            dragCues: dragCues,
            onDragStart: canWrite ? { startDrag($0) } : nil
        ) {
            emptyState
        }
        .refreshable { await store.load(env.api) }
        .onAppear { shown = true }
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        if store.isLoading, !store.hasLoaded {
            ScrollView { AnalyticsLoadingCards().padding(16) }
        } else if let error = store.errorMessage, store.deals.isEmpty {
            ErrorStateView(title: "Couldn't load deals", message: error) {
                await store.load(env.api)
            }
        } else if isBoard {
            board
        } else {
            List {
                Section {
                    VStack(spacing: 14) {
                        if !isSearching {
                            pipelineCard
                        }
                        PillSwitcher(
                            options: CRMDealScope.allCases,
                            selection: Binding(get: { scope }, set: { selectStatus($0.status, close: false) }),
                            label: \.shortTitle
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                if store.deals.isEmpty {
                    Section {
                        emptyState
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                } else if store.statusFilter == nil, !isSearching, !store.orderedStages.isEmpty {
                    groupedByStage
                } else {
                    Section {
                        ForEach(store.deals) { deal in
                            row(deal)
                        }
                    } header: {
                        CoverSectionHeader(title: isSearching ? "Results" : scope.title, count: store.deals.count)
                    }
                }
                Section {
                    CRMEndMarker(store.totalCount ?? store.deals.count, "deal")
                        .listRowBackground(Color.clear)
                    if store.hasMore {
                        CRMPartialNote(noun: "deals") { CRMRecords(kind: .deals, filter: store.recordsFilter) }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .readableMargins()
            .listSectionSpacing(18)
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .contentMargins(.top, 0, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .defaultScrollAnchor(SettingsDebug.anchor)
            .refreshable { await store.load(env.api) }
            .onAppear { shown = true }
        }
    }

    @ViewBuilder
    private var groupedByStage: some View {
        ForEach(store.orderedStages) { stage in
            let stageDeals = store.deals(inStage: stage.id)
            if !stageDeals.isEmpty {
                Section {
                    ForEach(stageDeals) { deal in
                        row(deal, showsStage: false)
                    }
                } header: {
                    CoverSectionHeader(
                        title: stage.name,
                        count: stageDeals.count,
                        color: CRMHex.color(stage.color) ?? WTheme.paused,
                        trailing: CRMFormat.compactCurrency(stageDeals.compactMap(\.value).reduce(0, +), code: currency)
                    )
                }
            }
        }
        let closed = store.closedDeals
        if !closed.isEmpty {
            Section {
                ForEach(closed) { deal in
                    row(deal)
                }
            } header: {
                CoverSectionHeader(title: "Closed", count: closed.count, color: WTheme.paused)
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if isSearching {
            CoverEmptyState(symbol: "magnifyingglass", color: WTheme.inkSecondary, title: "No matching deals", message: "Try a different search.")
        } else {
            switch scope {
            case .all:
                CoverEmptyState(symbol: "briefcase.fill", color: Tone.orange.color, title: "No deals yet", message: canWrite ? "Add one with the plus button, or let positive replies create them." : "Deals your team creates show up here.")
            case .open:
                CoverEmptyState(symbol: "circle.lefthalf.filled", color: WTheme.accent, title: "No open deals", message: "Deals still in play show up here.")
            case .won:
                CoverEmptyState(symbol: "trophy.fill", color: WTheme.positive, title: "No wins yet", message: "Deals you mark won land here. The first one is worth celebrating.")
            case .lost:
                CoverEmptyState(symbol: "xmark.seal.fill", color: WTheme.inkSecondary, title: "Nothing lost", message: "Deals marked lost show up here.")
            }
        }
    }

    // MARK: Row

    private func row(_ deal: CRMDeal, showsStage: Bool = true) -> some View {
        let stage = deal.stage ?? store.stage(deal.stageID)
        let status = deal.status ?? "open"
        let person = deal.contact?.displayName
        var details: [String] = []
        if let person { details.append(person) }
        if status == "open", let close = deal.expectedCloseDate {
            details.append("closes \(close.formatted(.dateTime.month(.abbreviated).day()))")
        } else if status == "won", let wonAt = deal.wonAt {
            details.append("won \(WFormat.ago(wonAt)) ago")
        }
        let cue = dragCues[deal.id]
        return HStack(spacing: 12) {
            WAvatar(name: person ?? deal.name, seed: deal.contactID ?? deal.id, size: 40)
                .overlay {
                    if let cue { Circle().stroke(cue.color, lineWidth: 2.5).padding(-3).accessibilityHidden(true) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if status != "open" {
                        Image(systemName: status == "won" ? "checkmark" : "xmark")
                            .font(.system(size: 8, weight: .heavy))
                            .foregroundStyle(.white)
                            .frame(width: 17, height: 17)
                            .background(status == "won" ? WTheme.positive : WTheme.paused, in: Circle())
                            .overlay(Circle().stroke(GroupedSurface.card, lineWidth: 2))
                            .offset(x: 3, y: 3)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(deal.name)
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(status == "lost" ? WTheme.inkSecondary : WTheme.ink)
                    .strikethrough(status == "lost", color: WTheme.inkTertiary)
                    .lineLimit(1)
                if !details.isEmpty {
                    Text(details.joined(separator: "  ·  "))
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                }
                if let cue {
                    Text("\(cue.name) is moving it")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(cue.color)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                if let value = deal.value {
                    Text(CRMFormat.currency(value, code: deal.currency))
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(status == "won" ? WTheme.positive : status == "lost" ? WTheme.inkTertiary : WTheme.ink)
                        .contentTransition(.numericText())
                }
                if showsStage, status == "open", let stage {
                    CRMColorChip(text: stage.name, hex: stage.color)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { opened = deal }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the deal")
        .animation(.snappy, value: status)
        .listRowBackground(Rectangle().fill(GroupedSurface.card))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 52 }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if canWrite, status == "open" {
                Button {
                    Task { await setStatus(deal, status: "won") }
                } label: {
                    Label("Won", systemImage: "trophy.fill")
                }
                .tint(WTheme.positive)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canWrite {
                Button {
                    editing = deal
                } label: {
                    Label("Edit", systemImage: "slider.horizontal.3")
                }
                .tint(WTheme.accent)
            }
        }
        .contextMenu {
            if canWrite {
                stageMoveMenu(deal)
                if status == "open" {
                    Button {
                        Task { await setStatus(deal, status: "won") }
                    } label: {
                        Label("Mark won", systemImage: "trophy")
                    }
                    Button(role: .destructive) {
                        Task { await setStatus(deal, status: "lost") }
                    } label: {
                        Label("Mark lost", systemImage: "xmark.seal")
                    }
                } else {
                    Button {
                        Task { await setStatus(deal, status: "open") }
                    } label: {
                        Label("Reopen", systemImage: "arrow.uturn.backward")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func stageMoveMenu(_ deal: CRMDeal) -> some View {
        let stages = store.selectedPipeline?.orderedStages ?? []
        if !stages.isEmpty {
            Menu("Move to stage") {
                ForEach(stages) { stage in
                    Button {
                        Task { await moveStage(deal, to: stage.id) }
                    } label: {
                        if deal.stageID == stage.id {
                            Label(stage.name, systemImage: "checkmark")
                        } else {
                            Text(stage.name)
                        }
                    }
                    .disabled(deal.stageID == stage.id)
                }
            }
        }
    }

    // MARK: Live

    /// One refetch per burst of audit pulses and teammates' hints.
    private func refresh() {
        refreshGate.request { await store.load(env.api) }
    }

    /// Deals on this board a teammate who is still online is dragging.
    private var dragCues: [String: LiveDragCue] {
        let shown = Set(store.deals.map(\.id))
        var cues: [String: LiveDragCue] = [:]
        for (dealID, mark) in peerDrags.marks where shown.contains(dealID) {
            guard let who = env.realtime.presence.identity(of: mark.userID) else { continue }
            cues[dealID] = LiveDragCue(userID: mark.userID, name: who.name ?? "A teammate")
        }
        return cues
    }

    /// Tells teammates on this pipeline which card is lifted; a drop or the fallback ends it.
    private func startDrag(_ dealID: String) {
        endDrag()
        guard let room = dealsRoom, room.isLive else { return }
        room.pushPatch(LiveCRMPatch.dealDrag(dealID, on: true))
        // A cancelled system drag reports nothing, so the lift ends on its own well inside the web's 20 second deadline.
        let watchdog = Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            endDrag()
        }
        localDrag = (dealID, room, watchdog)
    }

    private func endDrag() {
        guard let drag = localDrag else { return }
        localDrag = nil
        drag.watchdog.cancel()
        drag.room.pushPatch(LiveCRMPatch.dealDrag(drag.id, on: false))
    }

    /// After a write the server accepted: teammates on this pipeline refetch.
    private func signalMove(_ deal: CRMDeal, stageID: String?, orgID: String?, pipelineID: String?) {
        guard let stageID = stageID ?? deal.stageID, !stageID.isEmpty else { return }
        LiveSignal.send(env, LiveCRMPatch.deals(pipelineID), LiveCRMPatch.dealMove(deal.id, stageID: stageID), orgID: orgID)
    }

    // MARK: Mutations

    /// A new deal starts in the pipeline on screen.
    private var newDealDefaults: WorkspaceDocument {
        guard let pipeline = store.selectedPipeline else { return [:] }
        var defaults: WorkspaceDocument = ["pipeline_id": .string(pipeline.id)]
        if let first = pipeline.orderedStages.first(where: { $0.closed != true }) { defaults["stage_id"] = .string(first.id) }
        return defaults
    }

    // MARK: Mutations

    /// Every quick change runs through one action, so a refusal or a sign-in request is shown, not dropped.
    private func run(_ change: @escaping @MainActor () async throws -> Void) {
        guard canWrite else { return }
        action.run(change, in: env.session.currentOrgID, announce: false)
    }

    private func moveStage(_ deal: CRMDeal, to stageID: String) async {
        let body = store.stageBody(for: deal, stageID: stageID)
        let org = env.session.currentOrgID, pipeline = store.pipelineID
        run {
            try await store.update(env.api, deal: deal, body: body)
            signalMove(deal, stageID: body.stageID, orgID: org, pipelineID: pipeline)
        }
    }

    private func setStatus(_ deal: CRMDeal, status: String) async {
        let body = store.statusBody(for: deal, status: status)
        let org = env.session.currentOrgID, pipeline = store.pipelineID
        run {
            try await store.update(env.api, deal: deal, body: body)
            signalMove(deal, stageID: body.stageID, orgID: org, pipelineID: pipeline)
            if status == "won" { celebrate += 1 }
            await store.load(env.api)
        }
    }

    /// A card dropped on a stage lane moves there and reopens if closed; on Won or Lost it closes.
    private func drop(_ dealID: String, on target: CRMDealsBoardTarget) async {
        guard canWrite, let deal = store.deals.first(where: { $0.id == dealID }) else { return }
        let status = deal.status ?? "open"
        switch target {
        case let .stage(stageID):
            guard status != "open" || deal.stageID != stageID else { return }
            var body = store.stageBody(for: deal, stageID: stageID)
            if status != "open", body.status == nil { body.status = "open" }
            let reload = status != "open"
            let org = env.session.currentOrgID, pipeline = store.pipelineID
            run {
                try await store.update(env.api, deal: deal, body: body)
                signalMove(deal, stageID: body.stageID ?? stageID, orgID: org, pipelineID: pipeline)
                if reload { await store.load(env.api) }
            }
        case let .status(newStatus):
            guard status != newStatus else { return }
            await setStatus(deal, status: newStatus)
        }
    }
}

// MARK: - Drawer

/// Deals drawer: sky hero with the selected pipeline name and open/won badges,
/// the four status scopes, then the member's pipelines as a second selection
/// group (own sliding capsule) driving store.pipelineID.
private struct CRMDealsSidebar: View {
    let store: CRMDealsStore
    let topInset: CGFloat
    let revealed: Bool
    let onSelectStatus: (String?) -> Void
    let onSelectPipeline: (String) -> Void

    @Namespace private var activeNS

    var body: some View {
        CRMDrawer(title: "Deals", subtitle: store.selectedPipeline?.name, topInset: topInset) {
            if let open = store.statusCount("open") {
                CRMDrawerBadge(symbol: "briefcase.fill", text: "\(WFormat.compact(open)) open")
            }
            if let won = store.summary?.wonValue, won > 0 {
                CRMDrawerBadge(
                    symbol: "checkmark.seal.fill",
                    text: "\(CRMFormat.compactCurrency(won, code: store.displayCurrency)) won"
                )
            }
        } rows: {
            CRMDrawerSectionLabel("Status")
            ForEach(Array(CRMDealScope.allCases.enumerated()), id: \.element) { index, scope in
                CRMDrawerRow(
                    icon: scope.icon,
                    title: scope.title,
                    count: store.statusCount(scope.status),
                    selected: store.statusFilter == scope.status,
                    index: index,
                    revealed: revealed,
                    namespace: activeNS,
                    matchedID: "deals-status"
                ) {
                    onSelectStatus(scope.status)
                }
            }
            if !store.pipelines.isEmpty {
                CRMDrawerSectionLabel("Pipelines")
                ForEach(Array(store.pipelines.enumerated()), id: \.element.id) { offset, pipeline in
                    CRMDrawerRow(
                        icon: "briefcase",
                        title: pipeline.name,
                        count: store.pipelineDealCount(pipeline),
                        selected: store.pipelineID == pipeline.id,
                        index: CRMDealScope.allCases.count + offset,
                        revealed: revealed,
                        namespace: activeNS,
                        matchedID: "deals-pipeline"
                    ) {
                        onSelectPipeline(pipeline.id)
                    }
                }
            }
        }
    }
}

// MARK: - Edit sheet

/// Edits a deal, sending only changes after checking nobody saved it meanwhile; on HubSpot a closed stage and the outcome move together.
struct CRMDealEditSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: CRMDealsStore
    let deal: CRMDeal

    @State private var name: String
    @State private var valueText: String
    @State private var currency: String
    @State private var stageID: String?
    @State private var status: String
    @State private var lostReason: String
    @State private var owner: [String]
    @State private var hasCloseDate: Bool
    @State private var closeDate: Date
    @State private var confirmDiscard = false
    @State private var action = WorkspaceAction()

    init(store: CRMDealsStore, deal: CRMDeal) {
        self.store = store
        self.deal = deal
        _name = State(initialValue: deal.name)
        _valueText = State(initialValue: deal.value.map { NumberFormatter.dealValue.string(from: NSNumber(value: $0)) ?? "" } ?? "")
        _currency = State(initialValue: (deal.currency?.isEmpty == false ? deal.currency! : "USD").uppercased())
        _stageID = State(initialValue: deal.stageID)
        _status = State(initialValue: deal.status ?? "open")
        _lostReason = State(initialValue: deal.lostReason ?? "")
        _owner = State(initialValue: deal.assignedTo.map { [$0] } ?? [])
        _hasCloseDate = State(initialValue: deal.expectedCloseDate != nil)
        _closeDate = State(initialValue: deal.expectedCloseDate ?? Calendar.current.date(byAdding: .day, value: 30, to: .now) ?? .now)
    }

    private var stages: [CRMStage] { store.stages(of: deal) }
    private var stagesClose: Bool { store.stagesClose(deal) }
    private var provider: String { deal.external?.providerName ?? CRMProviderName.label(store.settings?.provider) }
    private var currencyOptions: [String] {
        let common = ["USD", "EUR", "GBP", "AUD", "CAD", "CHF", "JPY", "SEK", "NOK", "DKK", "PLN", "HUF", "INR", "BRL", "SGD", "NZD"]
        return common.contains(currency) ? common : [currency] + common
    }

    private var parsedValue: Double? {
        let trimmed = valueText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        return trimmed.isEmpty ? nil : Double(trimmed)
    }

    private var valueValid: Bool { valueText.trimmingCharacters(in: .whitespaces).isEmpty || (parsedValue.map { $0 >= 0 } ?? false) }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var valid: Bool { !trimmedName.isEmpty && trimmedName.count <= 255 && valueValid }

    private var changes: CRMDealUpdateBody {
        var body = CRMDealUpdateBody()
        if trimmedName != deal.name { body.name = trimmedName }
        if let parsedValue, parsedValue != deal.value { body.value = parsedValue }
        if currency != (deal.currency ?? "USD").uppercased() { body.currency = currency }
        if stageID != deal.stageID { body.stageID = stageID }
        if status != (deal.status ?? "open") { body.status = status }
        if status == "lost", lostReason != (deal.lostReason ?? "") { body.lostReason = lostReason }
        if let first = owner.first, first != deal.assignedTo { body.assignedTo = first }
        if hasCloseDate, closeDate != deal.expectedCloseDate { body.expectedCloseDate = closeDate }
        return body
    }

    private var dirty: Bool {
        let body = changes
        return body.name != nil || body.value != nil || body.currency != nil || body.stageID != nil || body.status != nil
            || body.lostReason != nil || body.assignedTo != nil || body.expectedCloseDate != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Deal") {
                    TextField("Name", text: $name)
                    HStack {
                        TextField("Value", text: $valueText)
                            .keyboardType(.decimalPad)
                            .monospacedDigit()
                        Picker("Currency", selection: $currency) {
                            ForEach(currencyOptions, id: \.self) { code in Text(code).tag(code) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    if !valueValid {
                        Text("Enter the value as a number.").font(.footnote).foregroundStyle(WTheme.negative)
                    }
                }
                if !stages.isEmpty {
                    Section {
                        Picker("Stage", selection: Binding(get: { stageID }, set: { pickStage($0) })) {
                            ForEach(stages) { stage in
                                Text(stage.name).tag(stage.id as String?)
                            }
                        }
                    } header: {
                        Text("Stage")
                    } footer: {
                        if stagesClose { Text("In \(provider), moving to a closed stage marks the deal won or lost.") }
                    }
                }
                Section("Outcome") {
                    Picker("Status", selection: Binding(get: { status }, set: { pickStatus($0) })) {
                        Text("Open").tag("open")
                        Text("Won").tag("won")
                        Text("Lost").tag("lost")
                    }
                    .pickerStyle(.segmented)
                    if status == "lost" {
                        TextField("Why it was lost", text: $lostReason, axis: .vertical)
                    }
                }
                Section {
                    WorkspaceSelection(title: "Owner", source: .members, selected: $owner)
                    Toggle("Expected close date", isOn: $hasCloseDate)
                        .disabled(deal.expectedCloseDate != nil)
                    if hasCloseDate {
                        DatePicker("Closes", selection: $closeDate, displayedComponents: .date)
                    }
                } footer: {
                    if deal.expectedCloseDate != nil { Text("A close date can be moved here but not removed.") }
                }
                if let url = deal.external?.webURL {
                    Section {
                        Link(destination: url) { Label("Open in \(provider)", systemImage: "arrow.up.right.square") }
                    } footer: {
                        Text("Saved changes go to \(provider) as well.")
                    }
                }
            }
            .navigationTitle("Edit deal")
            .navigationBarTitleDisplayMode(.inline)
            .presenceResource("deal:\(deal.id)", action: "editing")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if dirty { confirmDiscard = true } else { dismiss() } }
                        .confirmationDialog("Discard your changes to this deal?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                            Button("Discard changes", role: .destructive) { dismiss() }
                            Button("Keep editing", role: .cancel) {}
                        }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!valid || !dirty || action.busy)
                }
            }
            .interactiveDismissDisabled(dirty || action.busy)
            .workspaceAction(action)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func pickStage(_ id: String?) {
        stageID = id
        guard stagesClose, let stage = stages.first(where: { $0.id == id }) else { return }
        status = stage.closed == true ? (stage.won == true ? "won" : "lost") : "open"
    }

    private func pickStatus(_ next: String) {
        status = next
        guard stagesClose else { return }
        switch next {
        case "won": if let stage = stages.first(where: { $0.closed == true && $0.won == true }) { stageID = stage.id }
        case "lost": if let stage = stages.first(where: { $0.closed == true && $0.won != true }) { stageID = stage.id }
        default:
            if stages.first(where: { $0.id == stageID })?.closed == true, let open = stages.first(where: { $0.closed != true }) {
                stageID = open.id
            }
        }
    }

    private func save() {
        let body = changes
        let won = body.status == "won"
        let org = env.session.currentOrgID, pipeline = deal.pipelineID ?? store.pipelineID
        action.run({
            try await store.update(env.api, deal: deal, body: body, checked: true)
            // A new stage or status refreshes teammates on this pipeline's board, as a drag does.
            if body.stageID != nil || body.status != nil, let stage = body.stageID ?? deal.stageID {
                LiveSignal.send(env, LiveCRMPatch.deals(pipeline), LiveCRMPatch.dealMove(deal.id, stageID: stage), orgID: org)
            }
            if body.status != nil { await store.load(env.api) }
            if won { UINotificationFeedbackGenerator().notificationOccurred(.success) }
            dismiss()
        }, in: org, announce: false)
    }
}

private extension NumberFormatter {
    static let dealValue: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.maximumFractionDigits = 2
        return formatter
    }()
}

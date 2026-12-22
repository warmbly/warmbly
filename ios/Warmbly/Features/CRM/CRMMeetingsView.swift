import SwiftUI

/// Meetings browser presented from the settings hub: a next-up hero with a
/// live countdown and join button, today/upcoming/canceled tiles, and a
/// day-grouped agenda that opens each meeting. Members who manage contacts
/// log meetings by hand and delete the ones they logged; a booking from
/// Calendly or Cal.com is canceled or moved on that service's own page.
struct CRMMeetingsView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        // A workspace switch starts the agenda over instead of showing the last one's meetings.
        CRMMeetingsBrowser().id(env.session.currentOrgID ?? "")
    }
}

private struct CRMMeetingsBrowser: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var store = CRMMeetingsStore()
    @State private var pendingDelete: CRMMeeting?
    @State private var deleteError: String?
    @State private var opened: CRMMeeting?
    @State private var recording = false
    @State private var sidebarOpen = false
    @State private var shown = false
    @State private var lastNext: CRMMeeting?
    @State private var wide = false
    @FocusState private var searchFocused: Bool

    private var canWrite: Bool { env.session.canAct(.manageContacts) }
    private var isSearching: Bool { !store.query.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        NavigationStack {
            CRMBrowserShell(sidebarOpen: $sidebarOpen) {
                mainPane
            } drawer: { topInset in
                CRMMeetingsSidebar(
                    store: store,
                    topInset: topInset,
                    revealed: sidebarOpen,
                    onSelect: { select($0) },
                    onSelectStatus: { status in
                        withAnimation(.snappy) { store.status = status }
                        Task {
                            try? await Task.sleep(for: .milliseconds(280))
                            withAnimation(CRMBrowser.spring) { sidebarOpen = false }
                        }
                    }
                )
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $opened) { meeting in
                CRMMeetingDetailView(meeting: meeting, onDeleted: { store.remove(meeting.id) },
                                     latest: { store.meetings.first { $0.id == meeting.id } })
            }
        }
        .sheet(isPresented: $recording) {
            CRMMeetingRecordSheet { meeting in store.insert(meeting) }
        }
        .task(id: store.query) {
            if store.hasLoaded {
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled else { return }
            await store.load(env.api)
        }
        .onChange(of: store.scope) {
            Task { await store.load(env.api) }
        }
        .onChange(of: store.status) {
            Task { await store.load(env.api) }
        }
        .onChange(of: env.realtime.pulse(for: .meetings)) {
            Task { await store.load(env.api) }
        }
        .sensoryFeedback(.selection, trigger: store.scope)
        .confirmationDialog(
            "Delete this meeting?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { meeting in
            Button("Delete \(meeting.displayTitle)", role: .destructive) {
                Task { await delete(meeting) }
            }
        } message: { _ in
            Text("This only removes it from Warmbly. Nobody is told and no calendar changes.")
        }
        .alert("Couldn't delete meeting", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
    }

    // MARK: Drawer plumbing

    private func openSidebar() {
        withAnimation(CRMBrowser.spring) { sidebarOpen = true }
    }

    private func select(_ scope: CRMMeetingScope, close: Bool = true) {
        if let next = store.nextUpcoming { lastNext = next }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { store.scope = scope }
        guard close else { return }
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
                title: "Meetings",
                subtitle: store.hasLoaded ? Text(headerSubtitle) : nil,
                query: $store.query,
                searchPrompt: "Search meetings",
                searchFocused: $searchFocused,
                menuLabel: "Open meetings menu",
                onMenu: openSidebar
            ) {
                if canWrite {
                    HeaderPrimaryButton(symbol: "plus", label: "Record a meeting") { recording = true }
                }
                CoverCloseButton(label: "Close meetings") { dismiss() }
            }
            list
        }
        .background(GroupedSurface.page)
        .onGeometryChange(for: Bool.self) { $0.size.width >= SplitMetrics.detailMinContentWidth } action: { wide = $0 }
    }

    // MARK: Next up

    @ViewBuilder
    private var heroCard: some View {
        if let next = heroMeeting {
            NextMeetingCard(meeting: next, shown: shown)
        } else {
            HStack(spacing: 14) {
                SettingsIcon(symbol: "calendar", color: WTheme.accent, size: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Your calendar is clear")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(WTheme.ink)
                    Text("Booked calls from Calendly and Cal.com land here.")
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                }
                Spacer(minLength: 0)
            }
            .coverCard()
        }
    }

    /// The meeting the hero counts down to, kept while the past scope is open.
    private var heroMeeting: CRMMeeting? {
        store.nextUpcoming ?? lastNext
    }

    private var statsRow: some View {
        HStack(spacing: 10) {
            statTile("Today", value: store.count(for: .today) ?? 0, symbol: "sun.max.fill", tone: .amber, index: 0)
            statTile("Upcoming", value: store.count(for: .upcoming) ?? 0, symbol: "calendar.badge.clock", tone: .sky, index: 1)
            statTile("Canceled", value: store.summary?.canceled ?? 0, symbol: "calendar.badge.minus", tone: .rose, index: 2)
        }
    }

    private func statTile(_ title: String, value: Int, symbol: String, tone: Tone, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tone.color)
                .frame(width: 28, height: 28)
                .background(tone.background, in: Circle())
            CountUpText(value: shown ? Double(value) : 0, format: { WFormat.compact(Int($0.rounded())) })
                .font(.system(size: 22, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .animation(.spring(response: 0.9, dampingFraction: 0.9).delay(0.1 + Double(index) * 0.06), value: shown)
                .foregroundStyle(WTheme.ink)
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(WTheme.inkSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .surfaceCard(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .reveal(shown, index + 1)
    }

    // MARK: Agenda

    private struct DayGroup: Identifiable {
        let id: Date
        let title: String
        let isToday: Bool
        let meetings: [CRMMeeting]
    }

    private var dayGroups: [DayGroup] {
        let calendar = Calendar.current
        var order: [Date] = []
        var buckets: [Date: [CRMMeeting]] = [:]
        for meeting in store.visibleMeetings {
            let day = calendar.startOfDay(for: meeting.scheduledFor ?? .distantPast)
            if buckets[day] == nil { order.append(day) }
            buckets[day, default: []].append(meeting)
        }
        return order.map { day in
            DayGroup(id: day, title: dayTitle(day), isToday: calendar.isDateInToday(day), meetings: buckets[day] ?? [])
        }
    }

    private func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if day == .distantPast { return "Unscheduled" }
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInTomorrow(day) { return "Tomorrow" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        let sameYear = calendar.isDate(day, equalTo: .now, toGranularity: .year)
        return sameYear
            ? day.formatted(.dateTime.weekday(.wide).month(.wide).day())
            : day.formatted(.dateTime.month(.wide).day().year())
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        if store.isLoading, !store.hasLoaded {
            ScrollView { AnalyticsLoadingCards().padding(16) }
        } else if let error = store.errorMessage, store.meetings.isEmpty {
            ErrorStateView(title: "Couldn't load meetings", message: error) {
                await store.load(env.api)
            }
        } else if wide {
            HStack(alignment: .top, spacing: 0) {
                agenda(wide: true)
                rail
            }
        } else {
            agenda(wide: false)
        }
    }

    /// The wide layout's right column: the next call and the counts, beside the agenda.
    private var rail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                heroCard
                    .reveal(shown, 0)
                statsRow
            }
            .padding(.top, 4)
            .padding(.leading, 4)
            .padding(.trailing, 20)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .frame(width: 380)
    }

    private func agenda(wide: Bool) -> some View {
        List {
            Section {
                VStack(spacing: 12) {
                    if !wide, !isSearching {
                        heroCard
                            .reveal(shown, 0)
                        statsRow
                    }
                    PillSwitcher(
                        options: CRMMeetingScope.allCases,
                        selection: Binding(get: { store.scope }, set: { select($0, close: false) }),
                        label: \.title
                    )
                    .padding(.top, 2)
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            if store.visibleMeetings.isEmpty {
                Section {
                    emptyState
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            } else {
                ForEach(dayGroups) { group in
                    Section {
                        ForEach(group.meetings) { meeting in
                            row(meeting)
                        }
                    } header: {
                        CoverSectionHeader(
                            title: group.title,
                            count: group.meetings.count,
                            color: group.isToday ? WTheme.accent : nil,
                            pulsing: group.isToday && store.scope != .past
                        )
                    }
                }
                Section {
                    if store.nextCursor != nil {
                        CRMLoadMoreRow(loading: store.isLoadingMore, error: store.loadMoreError) {
                            Task { await store.loadMore(env.api) }
                        }
                    } else {
                        CRMEndMarker(endCount, "meeting")
                            .listRowBackground(Color.clear)
                    }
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

    /// Today is a client-side slice, so its exact count is the visible count.
    private var endCount: Int {
        if store.scope == .today { return store.visibleMeetings.count }
        return store.totalCount ?? store.visibleMeetings.count
    }

    @ViewBuilder
    private var emptyState: some View {
        if isSearching {
            CoverEmptyState(symbol: "magnifyingglass", color: WTheme.inkSecondary, title: "No matching meetings", message: "Try a different search.")
        } else {
            switch store.scope {
            case .upcoming:
                CoverEmptyState(
                    symbol: "calendar.badge.clock",
                    title: "No upcoming meetings",
                    message: "Meetings booked through Calendly, Cal.com or logged by hand show up here."
                )
            case .today:
                CoverEmptyState(symbol: "sun.max.fill", color: WTheme.warning, title: "Nothing today", message: "A clear day. Good time to follow up on replies.")
            case .past:
                CoverEmptyState(symbol: "clock.arrow.circlepath", color: WTheme.special, title: "No past meetings", message: "Meetings that already happened show up here.")
            case .all:
                CoverEmptyState(symbol: "calendar", title: "No meetings yet", message: "Meetings booked through Calendly, Cal.com or logged by hand show up here.")
            }
        }
    }

    // MARK: Row

    private func row(_ meeting: CRMMeeting) -> some View {
        let canceled = meeting.status == "canceled"
        let live = meeting.isLive
        return HStack(spacing: 12) {
            VStack(alignment: .trailing, spacing: 2) {
                if let start = meeting.scheduledFor {
                    Text(start.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 14.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(canceled ? WTheme.inkTertiary : WTheme.ink)
                } else {
                    Text("TBD")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                if let minutes = meeting.durationMinutes {
                    Text(minutes >= 60 && minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes) min")
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkTertiary)
                }
            }
            .frame(width: 66, alignment: .trailing)
            Capsule()
                .fill(live ? WTheme.positive : meeting.statusTone.color.opacity(canceled ? 0.35 : 0.85))
                .frame(width: 3.5)
                .padding(.vertical, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(meeting.displayTitle)
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(canceled ? WTheme.inkTertiary : WTheme.ink)
                    .strikethrough(canceled, color: WTheme.inkTertiary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let invitee = meeting.inviteeLabel, meeting.eventName?.isEmpty == false {
                        Text(invitee)
                            .lineLimit(1)
                    }
                    if meeting.source != "manual", !meeting.sourceLabel.isEmpty {
                        Text(meeting.sourceLabel)
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                }
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkSecondary)
                if live {
                    LiveTag()
                } else if meeting.status != "booked", meeting.status != nil {
                    StatusPill(text: meeting.statusLabel.prefix(1).uppercased() + meeting.statusLabel.dropFirst(), tone: meeting.statusTone)
                }
            }
            Spacer(minLength: 6)
            if let url = CRMMeeting.webURL(meeting.joinURL), store.scope != .past, !canceled {
                Link(destination: url) {
                    Image(systemName: "video.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(live ? .white : WTheme.accent)
                        .frame(width: 34, height: 34)
                        .background(live ? WTheme.positive : Tone.sky.background, in: Circle())
                }
                .buttonStyle(TapScaleStyle())
                .accessibilityLabel("Join meeting")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { opened = meeting }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the meeting")
        .listRowBackground(Rectangle().fill(GroupedSurface.card))
        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 14))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 90 }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canWrite, meeting.isManual {
                Button(role: .destructive) {
                    pendingDelete = meeting
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
        .contextMenu {
            Button { opened = meeting } label: { Label("Open", systemImage: "calendar") }
            if let url = CRMMeeting.webURL(meeting.joinURL), !canceled {
                Link(destination: url) { Label("Join", systemImage: "video") }
            }
            if !meeting.isManual, !canceled {
                if let url = meeting.schedulerURL(meeting.rescheduleURL) {
                    Link(destination: url) { Label("Reschedule on \(meeting.sourceLabel)", systemImage: "calendar") }
                }
                if let url = meeting.schedulerURL(meeting.cancelURL) {
                    Link(destination: url) { Label("Cancel on \(meeting.sourceLabel)", systemImage: "calendar.badge.minus") }
                }
            }
            if canWrite, meeting.isManual {
                Button(role: .destructive) {
                    pendingDelete = meeting
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    private var headerSubtitle: String {
        let upcoming = "\(store.count(for: .upcoming) ?? 0) upcoming"
        guard let status = store.status else { return upcoming }
        return "\(CRMMeeting.statusTitle(status)) only"
    }

    private func delete(_ meeting: CRMMeeting) async {
        do {
            try await store.delete(env.api, meeting: meeting)
        } catch {
            deleteError = error.localizedDescription
        }
    }
}

// MARK: - Next meeting

/// The hero: the next meeting with a live countdown, who it is with, and a
/// join button that turns green once the call is starting.
private struct NextMeetingCard: View {
    let meeting: CRMMeeting
    let shown: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let now = context.date
            let live = meeting.isLive(at: now)
            let soon = (meeting.scheduledFor?.timeIntervalSince(now) ?? .infinity) < 10 * 60
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 6) {
                    if live || soon {
                        PulsingDot(color: live ? WTheme.positive : WTheme.accent)
                    }
                    Text(live ? "Happening now" : "Next up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(live ? WTheme.positive : WTheme.inkSecondary)
                    Spacer()
                    if meeting.source != "manual", !meeting.sourceLabel.isEmpty {
                        Text(meeting.sourceLabel)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                }
                Text(countdown(now: now, live: live))
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(live ? WTheme.positive : WTheme.ink)
                    .contentTransition(.numericText(countsDown: true))
                    .animation(.snappy, value: countdown(now: now, live: live))
                HStack(spacing: 12) {
                    WAvatar(name: meeting.inviteeLabel ?? meeting.displayTitle, seed: meeting.inviteeEmail ?? meeting.id, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(meeting.displayTitle)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(WTheme.ink)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                if let url = CRMMeeting.webURL(meeting.joinURL) {
                    Link(destination: url) {
                        HStack(spacing: 8) {
                            Image(systemName: "video.fill")
                            Text(live ? "Join now" : "Join call")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(live || soon ? WTheme.positive : WTheme.ink, in: Capsule())
                    }
                    .buttonStyle(TapScaleStyle())
                    .animation(.snappy, value: live || soon)
                } else if let location = meeting.location, !location.isEmpty {
                    Label(location, systemImage: "mappin.and.ellipse")
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                }
            }
        }
        .coverCard()
    }

    private var subtitle: String {
        var parts: [String] = []
        if let invitee = meeting.inviteeLabel, meeting.eventName?.isEmpty == false { parts.append(invitee) }
        if let start = meeting.scheduledFor {
            var when = CRMFormat.meetingTime(start)
            when = when.prefix(1).uppercased() + when.dropFirst()
            if let end = meeting.endTime {
                when += " to " + end.formatted(date: .omitted, time: .shortened)
            }
            parts.append(when)
        }
        return parts.joined(separator: " · ")
    }

    private func countdown(now: Date, live: Bool) -> String {
        guard let start = meeting.scheduledFor else { return "Not scheduled" }
        if live {
            guard let end = meeting.endTime else { return "Started" }
            let left = max(1, Int(end.timeIntervalSince(now) / 60))
            return "\(left) min left"
        }
        let seconds = start.timeIntervalSince(now)
        if seconds < 60 { return "Starting now" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "In \(minutes) min" }
        let hours = minutes / 60
        if hours < 24 { return minutes % 60 == 0 ? "In \(hours) h" : "In \(hours) h \(minutes % 60) min" }
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: now), to: Calendar.current.startOfDay(for: start)).day ?? hours / 24
        return days == 1 ? "Tomorrow" : "In \(days) days"
    }
}

/// A small green "Live" tag for a meeting in progress.
private struct LiveTag: View {
    var body: some View {
        HStack(spacing: 5) {
            PulsingDot(color: WTheme.positive, size: 6)
            Text("Live")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WTheme.positive)
        }
    }
}

/// A dot with a soft ring breathing out of it.
private struct PulsingDot: View {
    var color: Color
    var size: CGFloat = 7
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .background {
                Circle()
                    .fill(color.opacity(0.35))
                    .scaleEffect(pulse ? 2.6 : 1)
                    .opacity(pulse ? 0 : 1)
            }
            .onAppear {
                withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { pulse = true }
            }
    }
}

extension CRMMeeting {
    var durationMinutes: Int? {
        guard let start = scheduledFor, let end = endTime, end > start else { return nil }
        return Int(end.timeIntervalSince(start) / 60)
    }

    func isLive(at now: Date = .now) -> Bool {
        guard status != "canceled", let start = scheduledFor else { return false }
        let end = endTime ?? start.addingTimeInterval(30 * 60)
        return start <= now && now < end
    }

    var isLive: Bool { isLive() }
}

// MARK: - Drawer

/// Meetings drawer: sky hero with a next-meeting badge (falling back to the
/// upcoming count) plus a live today badge, and the three timeframe scopes.
private struct CRMMeetingsSidebar: View {
    let store: CRMMeetingsStore
    let topInset: CGFloat
    let revealed: Bool
    let onSelect: (CRMMeetingScope) -> Void
    let onSelectStatus: (String?) -> Void

    @Namespace private var activeNS

    var body: some View {
        CRMDrawer(title: "Meetings", topInset: topInset) {
            if let next = store.nextUpcoming, let scheduled = next.scheduledFor {
                CRMDrawerBadge(symbol: "calendar.badge.clock", text: "Next \(CRMFormat.meetingTime(scheduled))")
            } else {
                CRMDrawerBadge(
                    symbol: "calendar.badge.clock",
                    text: "\(WFormat.compact(store.count(for: .upcoming) ?? 0)) upcoming"
                )
            }
            if let today = store.count(for: .today), today > 0 {
                CRMDrawerBadge(symbol: "sun.max.fill", text: "\(WFormat.compact(today)) today", live: true)
            }
        } rows: {
            CRMDrawerSectionLabel("Timeframe")
            ForEach(Array(CRMMeetingScope.allCases.enumerated()), id: \.element) { index, scope in
                CRMDrawerRow(
                    icon: scope.icon,
                    title: scope.title,
                    count: store.count(for: scope),
                    selected: store.scope == scope,
                    index: index,
                    revealed: revealed,
                    namespace: activeNS
                ) {
                    onSelect(scope)
                }
            }
            CRMDrawerSectionLabel("Status")
            let statuses: [String?] = [nil] + CRMMeeting.statuses.map { Optional($0) }
            ForEach(Array(statuses.enumerated()), id: \.offset) { offset, status in
                CRMDrawerRow(
                    icon: status == nil ? "line.3.horizontal.decrease" : "circle.fill",
                    title: status.map(CRMMeeting.statusTitle) ?? "Any status",
                    selected: store.status == status,
                    index: CRMMeetingScope.allCases.count + offset,
                    revealed: revealed,
                    namespace: activeNS,
                    matchedID: "meetings-status"
                ) {
                    onSelectStatus(status)
                }
            }
        }
    }
}

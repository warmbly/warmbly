import SwiftUI

/// The schedule fields this page owns, as the server has them or as drafted.
struct CampaignScheduleDraft: Equatable, Sendable {
    enum Field: CaseIterable, Sendable { case windows, timezone, entryDelay }

    /// Display order, Monday = 0.
    var windows: [[ScheduleInterval]]
    /// Empty follows the workspace time zone.
    var timezone: String
    var entryDelay: Int

    init(windows: [[ScheduleInterval]], timezone: String, entryDelay: Int) {
        self.windows = windows
        self.timezone = timezone
        self.entryDelay = entryDelay
    }

    init(_ campaign: Campaign) {
        windows = campaign.seedDisplayWindows()
        timezone = campaign.timezone ?? ""
        entryDelay = campaign.entryDelayMinutes ?? 0
    }

    var windowCount: Int { windows.reduce(0) { $0 + $1.count } }

    func same(_ field: Field, as other: CampaignScheduleDraft) -> Bool {
        switch field {
        case .windows: Self.normalized(windows) == Self.normalized(other.windows)
        case .timezone: timezone == other.timezone
        case .entryDelay: entryDelay == other.entryDelay
        }
    }

    func differences(from other: CampaignScheduleDraft) -> Set<Field> {
        Set(Field.allCases.filter { !same($0, as: other) })
    }

    mutating func take(_ field: Field, from other: CampaignScheduleDraft) {
        switch field {
        case .windows: windows = other.windows
        case .timezone: timezone = other.timezone
        case .entryDelay: entryDelay = other.entryDelay
        }
    }

    static func == (a: Self, b: Self) -> Bool { a.differences(from: b).isEmpty }

    /// Order within a day carries no meaning, so a reordered day is not an edit.
    private static func normalized(_ week: [[ScheduleInterval]]) -> [[ScheduleInterval]] {
        week.map { $0.sorted { ($0.start, $0.end) < ($1.start, $1.end) } }
    }
}

/// Weekly schedule as draggable 24h tracks or an accessible list; saves only fields this page changed.
struct CampaignSchedulePage: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    let store: CampaignDetailStore

    @State private var draft = CampaignScheduleDraft(windows: Array(repeating: [], count: 7), timezone: "", entryDelay: 0)
    /// The server's values the draft was started from (or last saved to).
    @State private var baseline = CampaignScheduleDraft(windows: Array(repeating: [], count: 7), timezone: "", entryDelay: 0)
    @State private var seededID: String?
    /// The workspace zone, known while the record follows it.
    @State private var workspaceZone: String?
    @State private var isSaving = false
    @State private var saveError: String?
    @State private var listMode: Bool?
    @State private var pickingZone = false
    @State private var confirmLeave = false
    @State private var confirmClearAll = false

    private var campaign: Campaign { store.campaign }
    private var canManage: Bool { CampaignAccess(session: env.session).editSchedule }
    private var stacked: Bool { typeSize.isAccessibilitySize }
    private var showList: Bool { listMode ?? stacked }

    private var latest: CampaignScheduleDraft { CampaignScheduleDraft(campaign) }
    private var changed: Set<CampaignScheduleDraft.Field> { draft.differences(from: baseline) }
    private var dirty: Bool { !changed.isEmpty }
    /// Fields edited here that someone else also changed since this draft started.
    private var conflicts: Set<CampaignScheduleDraft.Field> {
        guard !isSaving else { return [] }
        return changed.filter { !latest.same($0, as: baseline) && !latest.same($0, as: draft) }
    }
    private var activeDays: Int { draft.windows.filter { !$0.isEmpty }.count }
    private var recipientClock: Bool { campaign.timezoneMode == "recipient" }

    private var saveBlocker: String? {
        if !conflicts.isEmpty { return "Someone else changed this schedule. Choose which version to keep first." }
        if changed.contains(.windows), draft.windowCount == 0 { return "Add at least one sending window." }
        if changed.contains(.windows), draft.windows.contains(where: { $0.count > kMaxPerDay }) { return "A day can have at most 8 windows." }
        return nil
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if !conflicts.isEmpty { conflictBanner }
                summaryBar
                clockBar
                if canManage { presetsBar }
                modeBar
                Group {
                    if showList {
                        CampaignScheduleList(windows: $draft.windows, editable: canManage && !isSaving)
                    } else {
                        CampaignScheduleBoard(windows: $draft.windows, editable: canManage && !isSaving)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color(.separator).opacity(0.22), lineWidth: 1)
                )
                .padding(.horizontal, 12)
                .padding(.top, 4)
                entryDelayBar
                if canManage {
                    NavigationLink("Run dates, clock and other preferences") {
                        CampaignPreferences(detail: store)
                    }
                    .disabled(dirty || isSaving)
                    .padding(.top, 14)
                    if dirty {
                        Text("Save or discard your schedule changes before opening preferences.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }
                }
                footer
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .refreshable { await store.refresh(env.api) }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Schedule")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(dirty && !isSaving)
        .toolbar {
            if dirty && !isSaving {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Discard") { confirmLeave = true }
                }
            }
            if canManage, dirty || isSaving {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await save() }
                    } label: {
                        if isSaving { ProgressView().controlSize(.small) }
                        else { Text("Save").fontWeight(.semibold) }
                    }
                    .disabled(isSaving || saveBlocker != nil)
                    .accessibilityHint(saveBlocker ?? "")
                }
            }
        }
        .onAppear(perform: seed)
        .onChange(of: campaign.id) { seed() }
        .onChange(of: latest) { adoptServer() }
        .sheet(isPresented: $pickingZone) {
            NavigationStack {
                CampaignTimeZoneList(selection: $draft.timezone)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { pickingZone = false } }
                    }
            }
        }
        .confirmationDialog("Discard schedule changes?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Discard and leave", role: .destructive) {
                draft = baseline
                dismiss()
            }
            Button("Discard and keep editing", role: .destructive) { draft = baseline }
            Button("Keep editing", role: .cancel) {}
        } message: {
            Text("Your unsaved windows, time zone and first-email delay go back to what is saved.")
        }
        .confirmationDialog("Clear every window?", isPresented: $confirmClearAll, titleVisibility: .visible) {
            Button("Clear all days", role: .destructive) {
                withAnimation(.snappy) { draft.windows = Array(repeating: [], count: 7) }
            }
        } message: {
            Text("Nothing is saved until you tap Save, and a schedule needs at least one window to save.")
        }
        .alert("Couldn't save schedule", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(saveError ?? "") }
    }

    // MARK: Header

    private var conflictBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Changed elsewhere", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WTheme.negative)
            Text("Someone saved a different \(conflicts.map(Self.fieldName).sorted().joined(separator: ", ")) while you were editing.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ViewThatFits {
                HStack(spacing: 10) { conflictButtons }
                VStack(alignment: .leading, spacing: 8) { conflictButtons }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    @ViewBuilder
    private var conflictButtons: some View {
        Button("Load theirs") {
            let server = latest
            for field in conflicts {
                draft.take(field, from: server)
                baseline.take(field, from: server)
            }
        }
        .buttonStyle(.bordered)
        Button("Keep mine") {
            let server = latest
            for field in conflicts { baseline.take(field, from: server) }
        }
        .buttonStyle(.borderedProminent)
    }

    private static func fieldName(_ field: CampaignScheduleDraft.Field) -> String {
        switch field {
        case .windows: "sending windows"
        case .timezone: "time zone"
        case .entryDelay: "first-email delay"
        }
    }

    private var summaryBar: some View {
        VStack(alignment: .leading, spacing: 1) {
            EyebrowLabel("Weekly sending windows")
            if draft.windowCount == 0 {
                Text(canManage ? "No windows yet. Add one to a day below." : "No sending windows are set.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.negative)
            } else {
                Text("\(draft.windowCount) window\(draft.windowCount == 1 ? "" : "s") across \(activeDays) day\(activeDays == 1 ? "" : "s")")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    /// Which clock the windows are read on, and the zone that applies.
    private var clockBar: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                EyebrowLabel(recipientClock ? "Each lead's clock" : "Sending clock")
                Text(clockExplanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: stacked ? .infinity : nil, alignment: .leading)
            if !stacked { Spacer(minLength: 8) }
            zoneMenu
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var zoneLabel: String {
        if draft.timezone.isEmpty {
            if let workspaceZone { return "Workspace · \(Self.cityName(workspaceZone))" }
            return "Workspace time zone"
        }
        return Self.cityName(draft.timezone)
    }

    /// The zone name for prose, never a guess.
    private var zoneProse: String {
        if draft.timezone.isEmpty {
            if let workspaceZone { return "the workspace time zone (\(workspaceZone.replacingOccurrences(of: "_", with: " ")))" }
            return "the workspace time zone"
        }
        return draft.timezone.replacingOccurrences(of: "_", with: " ")
    }

    private var clockExplanation: String {
        let follows = draft.timezone.isEmpty ? " It moves with the workspace's zone when that changes." : ""
        if recipientClock {
            return "Windows are read in each lead's own time zone, from their record. Leads with no known location use \(zoneProse).\(follows)"
        }
        return "Windows are read in \(zoneProse).\(follows)"
    }

    private var zoneMenu: some View {
        Menu {
            Picker("Time zone", selection: $draft.timezone) {
                Text(workspaceZone.map { "Follow workspace (\(Self.cityName($0)))" } ?? "Follow workspace").tag("")
                ForEach(zoneChoices, id: \.self) { zone in
                    Text(zone == TimeZone.current.identifier ? "\(Self.cityName(zone)) (this device)" : Self.cityName(zone)).tag(zone)
                }
            }
            Button {
                pickingZone = true
            } label: {
                Label("All time zones…", systemImage: "magnifyingglass")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "globe")
                    .imageScale(.small)
                Text(zoneLabel)
                    .font(.subheadline)
                    .lineLimit(stacked ? 3 : 1)
                    .multilineTextAlignment(.leading)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
            }
            .foregroundStyle(canManage ? WTheme.accent : Color.secondary)
        }
        .disabled(!canManage || isSaving)
        .accessibilityLabel("Time zone")
        .accessibilityValue(zoneLabel)
    }

    /// The saved and drafted zones, however uncommon, plus this device's zone as an explicit choice.
    private var zoneChoices: [String] {
        var list = [String]()
        for zone in [baseline.timezone, draft.timezone, latest.timezone, TimeZone.current.identifier] where !zone.isEmpty && !list.contains(zone) {
            list.append(zone)
        }
        return list
    }

    private var presetsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                EyebrowLabel("Presets")
                presetChip("Weekdays 9–5") { (0..<7).map { $0 < 5 ? [ScheduleInterval(start: 540, end: 1020)] : [] } }
                presetChip("Every day 9–5") { Array(repeating: [ScheduleInterval(start: 540, end: 1020)], count: 7) }
                Button { confirmClearAll = true } label: { chipLabel("Clear all") }
                    .buttonStyle(TapScaleStyle())
                    .disabled(!canManage || isSaving || draft.windowCount == 0)
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 6)
    }

    private func presetChip(_ title: String, build: @escaping () -> [[ScheduleInterval]]) -> some View {
        Button {
            withAnimation(.snappy) { draft.windows = build() }
        } label: { chipLabel(title) }
        .buttonStyle(TapScaleStyle())
        .disabled(!canManage || isSaving)
    }

    private func chipLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(minHeight: 30)
            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
            .overlay(Capsule().strokeBorder(Color(.separator).opacity(0.4), lineWidth: 1))
    }

    private var modeBar: some View {
        Picker("Layout", selection: Binding(get: { showList }, set: { listMode = $0 })) {
            Text("Timeline").tag(false)
            Text("List").tag(true)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    /// The wait before a contact's FIRST email, counted from when they entered the campaign.
    private var entryDelayBar: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            VStack(alignment: .leading, spacing: 1) {
                EyebrowLabel("Before the first email")
                Text("Counted from when the contact entered this campaign.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !stacked { Spacer(minLength: 8) }
            Menu {
                Picker("Delay", selection: $draft.entryDelay) {
                    ForEach(entryDelayChoices, id: \.self) { minutes in
                        Text(CampaignSchedulePage.entryDelayLabel(minutes)).tag(minutes)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "hourglass")
                        .imageScale(.small)
                    Text(CampaignSchedulePage.entryDelayLabel(draft.entryDelay))
                        .font(.subheadline)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                }
                .foregroundStyle(canManage ? WTheme.accent : Color.secondary)
            }
            .disabled(!canManage || isSaving)
            .accessibilityLabel("Before the first email")
            .accessibilityValue(CampaignSchedulePage.entryDelayLabel(draft.entryDelay))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 16)
    }

    /// The presets plus the saved and drafted values, so a custom delay set on the web is kept.
    private var entryDelayChoices: [Int] {
        var list = [0, 60, 240, 1440, 2880, 4320, 10080]
        for minutes in [draft.entryDelay, baseline.entryDelay] where !list.contains(minutes) { list.append(minutes) }
        return list.sorted()
    }

    static func entryDelayLabel(_ minutes: Int) -> String {
        if minutes <= 0 { return "Immediately" }
        if minutes % 1440 == 0 {
            let days = minutes / 1440
            if days == 7 { return "1 week" }
            return "\(days) day\(days == 1 ? "" : "s")"
        }
        if minutes % 60 == 0 {
            let hours = minutes / 60
            return "\(hours) hour\(hours == 1 ? "" : "s")"
        }
        return "\(minutes) minute\(minutes == 1 ? "" : "s")"
    }

    private var footer: some View {
        Text(showList
             ? "Each day is independent and may have up to 8 windows. Tap a window to set exact times."
             : "Each day is independent. Tap an empty stretch to add a window, drag a bar to move it, tap it for exact times, or touch and hold a day for more. Overlapping windows merge.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: State

    private func seed() {
        guard seededID != campaign.id else { return }
        seededID = campaign.id
        let server = latest
        draft = server
        baseline = server
        noteWorkspaceZone()
    }

    /// Takes the server's value for every field not edited here; an edited one converges when it matches.
    private func adoptServer() {
        guard !isSaving, seededID == campaign.id else { return }
        let server = latest
        for field in CampaignScheduleDraft.Field.allCases where !server.same(field, as: baseline) {
            if draft.same(field, as: baseline) {
                draft.take(field, from: server)
                baseline.take(field, from: server)
            } else if draft.same(field, as: server) {
                baseline.take(field, from: server)
            }
        }
        noteWorkspaceZone()
    }

    private func noteWorkspaceZone() {
        if (campaign.timezone ?? "").isEmpty, let zone = campaign.effectiveTimezone, !zone.isEmpty {
            workspaceZone = zone
        }
    }

    private func save() async {
        guard !isSaving, canManage, saveBlocker == nil else { return }
        let fields = changed
        guard !fields.isEmpty else { return }
        // Held before the first await so a second tap can't start another.
        isSaving = true
        defer {
            isSaving = false
            adoptServer()
        }
        let snapshot = draft
        let campaignID = campaign.id
        let follows = workspaceZone
        guard let scope = await store.writeScope(env.api), campaignID == store.campaign.id, canManage else {
            saveError = WorkspaceAsk<Void>.outdated
            return
        }
        var body = CampaignUpdateBody()
        let wire = Campaign.wireWindows(fromDisplay: snapshot.windows)
        if fields.contains(.windows) { body.scheduleWindows = wire }
        if fields.contains(.timezone) { body.timezone = snapshot.timezone }
        if fields.contains(.entryDelay) { body.entryDelayMinutes = snapshot.entryDelay }
        let ok = await store.update(env.api, body: body, scope: scope) { c in
            if fields.contains(.windows) { c.scheduleWindows = wire.map { Optional($0) } }
            if fields.contains(.timezone) {
                c.timezone = snapshot.timezone
                c.effectiveTimezone = snapshot.timezone.isEmpty ? follows : snapshot.timezone
            }
            if fields.contains(.entryDelay) { c.entryDelayMinutes = snapshot.entryDelay }
        }
        if ok, store.campaign.id == campaignID {
            // Only what was sent becomes saved; edits made while waiting stay unsaved.
            for field in fields { baseline.take(field, from: snapshot) }
        } else {
            saveError = store.actionError ?? "The schedule wasn't saved. Your changes are still here; check the schedule and try again."
            store.actionError = nil
        }
    }

    static func cityName(_ identifier: String) -> String {
        (identifier.split(separator: "/").last.map(String.init) ?? identifier)
            .replacingOccurrences(of: "_", with: " ")
    }
}

// MARK: - Shared week editing

private let kDay = 1440
private let kSnap = 30
private let kMinDur = 30
private let kMaxPerDay = 8

private let scheduleDayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

/// Edits shared by the timeline and the list; each touches only the day it names.
private enum ScheduleWeek {
    /// A fresh ~2h window in the day's first free gap, kept an hour clear of neighbours; nil when full.
    static func adding(to day: [ScheduleInterval]) -> [ScheduleInterval]? {
        let sorted = day.sorted { $0.start < $1.start }
        guard !sorted.isEmpty else { return [ScheduleInterval(start: 9 * 60, end: 17 * 60)] }
        guard sorted.count < kMaxPerDay, let slot = freeSlot(in: sorted) else { return nil }
        return merge(sorted + [slot])
    }

    private static func freeSlot(in sorted: [ScheduleInterval]) -> ScheduleInterval? {
        let gap = 60
        let dur = 120
        if let last = sorted.last, kDay - last.end >= gap + kMinDur {
            let start = last.end + gap
            return ScheduleInterval(start: start, end: min(start + dur, kDay))
        }
        if let first = sorted.first, first.start >= gap + kMinDur {
            let end = first.start - gap
            return ScheduleInterval(start: max(0, end - dur), end: end)
        }
        var cursor = sorted.first?.end ?? 0
        for iv in sorted.dropFirst() {
            if iv.start - cursor >= 2 * gap + kMinDur {
                let start = cursor + gap
                return ScheduleInterval(start: start, end: min(start + dur, iv.start - gap))
            }
            cursor = max(cursor, iv.end)
        }
        return nil
    }

    /// Moves one window by a whole number of minutes, keeping its length and its own minute offset.
    static func shifted(_ iv: ScheduleInterval, by delta: Int) -> ScheduleInterval {
        let dur = iv.end - iv.start
        let start = clampInt(iv.start + delta, 0, kDay - dur)
        return ScheduleInterval(start: start, end: start + dur)
    }
}

// MARK: - The timeline

struct CampaignScheduleBoard: View {
    @Binding var windows: [[ScheduleInterval]]
    let editable: Bool

    private static let dayShort = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    private static let hourMarks = [0, 6, 12, 18, 24]
    private static let labelW: CGFloat = 46
    private static let rowH: CGFloat = 54
    private static let barH: CGFloat = 38
    private static let minBar: CGFloat = 38

    /// Sky-400 to sky-500 keeps white legible while feeling airy.
    private static let barGradient = LinearGradient(
        colors: [
            Color.dynamic(light: 0x38BDF8, dark: 0x0EA5E9),
            Color.dynamic(light: 0x0EA5E9, dark: 0x0369A1),
        ],
        startPoint: .top, endPoint: .bottom
    )

    private var todayIndex: Int { (Calendar.current.component(.weekday, from: Date()) + 5) % 7 }

    @State private var active: BlockDrag?
    @State private var editing: WindowRef?

    var body: some View {
        VStack(spacing: 8) {
            axisHeader
            VStack(spacing: 8) {
                ForEach(0..<7, id: \.self) { day in
                    dayRow(day)
                }
            }
        }
        .scheduleWindowEditor($editing, windows: $windows, editable: editable)
    }

    // MARK: Axis header

    private var axisHeader: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: Self.labelW)
            GeometryReader { geo in
                let W = geo.size.width
                ZStack(alignment: .topLeading) {
                    ForEach(Self.hourMarks, id: \.self) { h in
                        Text(hourLabel(h))
                            .font(.system(size: 9))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                            .frame(width: 24, alignment: alignFor(h))
                            .offset(x: clampF(x(h * 60, W) - 12, 0, max(0, W - 24)))
                    }
                }
            }
            .frame(height: 12)
        }
        .accessibilityHidden(true)
    }

    private func alignFor(_ h: Int) -> Alignment {
        if h == 0 { return .leading }
        if h == 24 { return .trailing }
        return .center
    }

    // MARK: One day

    private func dayRow(_ day: Int) -> some View {
        let on = !windows[day].isEmpty
        let isToday = day == todayIndex
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(Self.dayShort[day])
                        .font(.system(size: 13, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? AnyShapeStyle(Color.primary) : AnyShapeStyle(Color.secondary))
                    if isToday {
                        Circle().fill(WTheme.accent).frame(width: 4, height: 4)
                    }
                }
                if editable {
                    Button { addWindow(day) } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(WTheme.accent)
                            .frame(width: 26, height: 20)
                            .background(Tone.sky.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(TapScaleStyle())
                    .disabled(windows[day].count >= kMaxPerDay)
                    .accessibilityLabel("Add a window on \(scheduleDayNames[day])")
                }
            }
            .frame(width: Self.labelW, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                if editable {
                    Button { copyToAll(day) } label: { Label("Copy \(scheduleDayNames[day]) to all days", systemImage: "doc.on.doc") }
                    if on {
                        Button(role: .destructive) { clearDay(day) } label: { Label("Clear \(scheduleDayNames[day])", systemImage: "xmark") }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(scheduleDayNames[day])
            .accessibilityActions {
                if editable {
                    Button("Copy \(scheduleDayNames[day]) to all days") { copyToAll(day) }
                    if on { Button("Clear \(scheduleDayNames[day])") { clearDay(day) } }
                }
            }

            GeometryReader { geo in
                track(day: day, W: geo.size.width, isToday: isToday)
            }
            .frame(height: Self.rowH)
        }
        .frame(height: Self.rowH)
    }

    private func track(day: Int, W: CGFloat, isToday: Bool) -> some View {
        let on = !windows[day].isEmpty
        return ZStack(alignment: .leading) {
            // The empty track: tap anywhere blank to drop a window at that time.
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isToday ? AnyShapeStyle(WTheme.accent.opacity(0.05)) : AnyShapeStyle(Color(.systemBackground).opacity(0.7)))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(.separator).opacity(0.3), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .conditionalGesture(editable, SpatialTapGesture().onEnded { v in
                    addWindow(day, at: v.location.x, W: W)
                })
                .accessibilityHidden(true)
            ForEach(Self.hourMarks.dropFirst().dropLast(), id: \.self) { h in
                Rectangle()
                    .fill(Color(.separator).opacity(0.4))
                    .frame(width: 0.5)
                    .frame(maxHeight: .infinity)
                    .offset(x: x(h * 60, W))
                    .accessibilityHidden(true)
            }
            if editable {
                gapHints(day: day, W: W)
            }
            if !on {
                Text(editable ? "Add a sending window" : "No sending")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(editable ? AnyShapeStyle(WTheme.accent.opacity(0.55)) : AnyShapeStyle(Color.secondary))
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            ForEach(Array(windows[day].enumerated()), id: \.offset) { idx, iv in
                bar(day: day, idx: idx, iv: iv, W: W)
            }
        }
        .frame(height: Self.rowH)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func gapHints(day: Int, W: CGFloat) -> some View {
        if !windows[day].isEmpty {
            let centers = gapCenters(day: day, W: W)
            ForEach(Array(centers.enumerated()), id: \.offset) { _, cx in
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WTheme.accent.opacity(0.32))
                    .frame(width: 16)
                    .offset(x: cx - 8)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func gapCenters(day: Int, W: CGFloat) -> [CGFloat] {
        let sorted = windows[day].sorted { $0.start < $1.start }
        var out: [CGFloat] = []
        var cursor = 0
        func consider(_ from: Int, _ to: Int) {
            let px = CGFloat(to - from) / CGFloat(kDay) * W
            guard to - from >= 120, px >= 44 else { return }
            out.append(x((from + to) / 2, W))
        }
        for iv in sorted {
            consider(cursor, iv.start)
            cursor = max(cursor, iv.end)
        }
        consider(cursor, kDay)
        return out
    }

    // MARK: A window bar

    private func bar(day: Int, idx: Int, iv: ScheduleInterval, W: CGFloat) -> some View {
        let left = x(iv.start, W)
        let raw = x(iv.end, W) - left
        let w = max(raw, Self.minBar)
        let wide = w >= 86
        return ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Self.barGradient)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
                )
                .shadow(color: Color(hex: 0x0EA5E9).opacity(0.16), radius: 2.5, y: 1)

            HStack(spacing: 4) {
                if wide, editable {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                Text(wide ? "\(fmt(iv.start)) – \(fmt(iv.end))" : fmt(iv.start))
                    .font(.system(size: 10.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.22), radius: 0.5, y: 0.5)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 7)
        }
        .frame(width: w, height: Self.barH)
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onTapGesture { if editable { editing = WindowRef(day: day, idx: idx) } }
        .conditionalGesture(editable, moveGesture(day: day, idx: idx, W: W))
        .offset(x: left)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(scheduleDayNames[day]) window")
        .accessibilityValue("\(spoken(iv.start)) to \(spoken(iv.end))")
        .accessibilityHint(editable ? "Swipe up or down to move it 30 minutes. Double-tap to set exact times." : "")
        .accessibilityAddTraits(editable ? .isButton : [])
        .accessibilityAction { if editable { editing = WindowRef(day: day, idx: idx) } }
        .accessibilityAdjustableAction { direction in
            guard editable else { return }
            switch direction {
            case .increment: nudge(day: day, idx: idx, by: kSnap)
            case .decrement: nudge(day: day, idx: idx, by: -kSnap)
            @unknown default: break
            }
        }
        .accessibilityActions {
            if editable {
                Button("Set exact times") { editing = WindowRef(day: day, idx: idx) }
                Button("Remove window") { removeWindow(day, idx) }
            }
        }
    }

    // MARK: Gestures

    // Global space keeps translation stable while the bar re-lays-out under the finger.
    private func moveGesture(day: Int, idx: Int, W: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { g in applyDrag(day: day, idx: idx, delta: g.translation.width, span: W) }
            .onEnded { _ in endDrag(day: day) }
    }

    private func applyDrag(day: Int, idx: Int, delta: CGFloat, span W: CGFloat) {
        guard editable, W > 0, idx < windows[day].count else { return }
        if active == nil {
            active = BlockDrag(day: day, idx: idx, orig: windows[day][idx])
        }
        guard let a = active, a.day == day, a.idx == idx else { return }
        // The offset snaps, not the times, so a 9:15 window moves to 9:45, never to 9:30.
        let deltaMin = snap(Int((delta / W) * CGFloat(kDay)))
        windows[day][idx] = ScheduleWeek.shifted(a.orig, by: deltaMin)
    }

    private func endDrag(day: Int) {
        active = nil
        withAnimation(.snappy) { windows[day] = merge(windows[day]) }
    }

    private func nudge(day: Int, idx: Int, by delta: Int) {
        guard idx < windows[day].count else { return }
        windows[day][idx] = ScheduleWeek.shifted(windows[day][idx], by: delta)
        windows[day] = merge(windows[day])
    }

    // MARK: Mutations

    private func addWindow(_ day: Int) {
        guard editable, let next = ScheduleWeek.adding(to: windows[day]) else { return }
        withAnimation(.snappy) { windows[day] = next }
    }

    /// Drops a ~2h window centred on the tapped time inside that gap; touching a neighbour merges.
    private func addWindow(_ day: Int, at px: CGFloat, W: CGFloat) {
        guard editable, W > 0, windows[day].count < kMaxPerDay else { return }
        let tap = clampInt(snap(Int(px / W * CGFloat(kDay))), 0, kDay)
        let sorted = windows[day].sorted { $0.start < $1.start }
        if sorted.contains(where: { tap >= $0.start && tap < $0.end }) { return }
        var lo = 0, hi = kDay
        for iv in sorted {
            if iv.end <= tap { lo = max(lo, iv.end) }
            if iv.start >= tap { hi = min(hi, iv.start); break }
        }
        guard hi - lo >= kMinDur else { return }
        let dur = min(120, hi - lo)
        let start = clampInt(snap(tap - dur / 2), lo, hi - dur)
        let end = min(start + dur, hi)
        withAnimation(.snappy) { windows[day] = merge(windows[day] + [ScheduleInterval(start: start, end: end)]) }
    }

    private func removeWindow(_ day: Int, _ idx: Int) {
        guard editable, idx < windows[day].count else { return }
        withAnimation(.snappy) { _ = windows[day].remove(at: idx) }
    }

    private func clearDay(_ day: Int) {
        guard editable else { return }
        withAnimation(.snappy) { windows[day] = [] }
    }

    private func copyToAll(_ day: Int) {
        guard editable else { return }
        let src = windows[day]
        withAnimation(.snappy) { windows = Array(repeating: src, count: 7) }
    }

    // MARK: Geometry helpers

    private func x(_ minutes: Int, _ W: CGFloat) -> CGFloat {
        CGFloat(minutes) / CGFloat(kDay) * W
    }

    private func hourLabel(_ h: Int) -> String {
        let hh = h % 24
        let ampm = hh < 12 ? "a" : "p"
        let h12 = hh % 12 == 0 ? 12 : hh % 12
        return "\(h12)\(ampm)"
    }
}

// MARK: - The list

/// Every window as a row: the non-drag way to add, adjust, copy and remove, and the layout at large text sizes.
struct CampaignScheduleList: View {
    @Binding var windows: [[ScheduleInterval]]
    let editable: Bool

    @State private var editing: WindowRef?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(0..<7, id: \.self) { day in
                daySection(day)
                if day < 6 { Divider() }
            }
        }
        .scheduleWindowEditor($editing, windows: $windows, editable: editable)
    }

    private func daySection(_ day: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(scheduleDayNames[day])
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if editable {
                    Menu {
                        Button {
                            if let next = ScheduleWeek.adding(to: windows[day]) { withAnimation(.snappy) { windows[day] = next } }
                        } label: { Label("Add a window", systemImage: "plus") }
                            .disabled(windows[day].count >= kMaxPerDay)
                        Button {
                            let src = windows[day]
                            withAnimation(.snappy) { windows = Array(repeating: src, count: 7) }
                        } label: { Label("Copy to all days", systemImage: "doc.on.doc") }
                        if !windows[day].isEmpty {
                            Button(role: .destructive) {
                                withAnimation(.snappy) { windows[day] = [] }
                            } label: { Label("Clear \(scheduleDayNames[day])", systemImage: "xmark") }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .imageScale(.large)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("\(scheduleDayNames[day]) actions")
                }
            }
            if windows[day].isEmpty {
                Text("No sending")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(windows[day].enumerated()), id: \.offset) { idx, iv in
                Button {
                    editing = WindowRef(day: day, idx: idx)
                } label: {
                    HStack {
                        Image(systemName: "clock")
                            .foregroundStyle(WTheme.accent)
                        Text("\(longTime(iv.start)) – \(longTime(iv.end))")
                            .monospacedDigit()
                            .foregroundStyle(Color.primary)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        if editable {
                            Image(systemName: "chevron.right")
                                .imageScale(.small)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!editable)
                .accessibilityLabel("\(scheduleDayNames[day]) window")
                .accessibilityValue("\(spoken(iv.start)) to \(spoken(iv.end))")
            }
            if editable, windows[day].isEmpty {
                Button {
                    if let next = ScheduleWeek.adding(to: windows[day]) { withAnimation(.snappy) { windows[day] = next } }
                } label: {
                    Label("Add a window", systemImage: "plus")
                        .frame(minHeight: 44)
                }
            }
        }
    }
}

// MARK: - Exact times

private struct WindowRef: Identifiable {
    let day: Int
    let idx: Int
    var id: String { "\(day)-\(idx)" }
}

private extension View {
    /// The exact-times sheet both layouts open; editable only while the member may manage.
    func scheduleWindowEditor(_ editing: Binding<WindowRef?>, windows: Binding<[[ScheduleInterval]]>, editable: Bool) -> some View {
        sheet(item: editing) { ref in
            if editable, ref.idx < windows.wrappedValue[ref.day].count {
                ScheduleWindowEditor(
                    interval: Binding(
                        get: {
                            let day = windows.wrappedValue[ref.day]
                            return day.indices.contains(ref.idx) ? day[ref.idx] : ScheduleInterval(start: 0, end: 60)
                        },
                        set: { if windows.wrappedValue[ref.day].indices.contains(ref.idx) { windows.wrappedValue[ref.day][ref.idx] = $0 } }
                    ),
                    dayName: scheduleDayNames[ref.day],
                    onDelete: {
                        if windows.wrappedValue[ref.day].indices.contains(ref.idx) {
                            withAnimation(.snappy) { _ = windows.wrappedValue[ref.day].remove(at: ref.idx) }
                        }
                        editing.wrappedValue = nil
                    },
                    onDone: {
                        withAnimation(.snappy) { windows.wrappedValue[ref.day] = merge(windows.wrappedValue[ref.day]) }
                        editing.wrappedValue = nil
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
    }
}

/// Start and end to the minute, plus remove; each picker changes only its own end of the window.
private struct ScheduleWindowEditor: View {
    @Binding var interval: ScheduleInterval
    let dayName: String
    let onDelete: () -> Void
    let onDone: () -> Void

    @State private var confirmRemove = false

    // A fixed UTC clock, so a daylight-saving day on this device never shifts the picked minute.
    private static let utc = TimeZone(identifier: "UTC") ?? .gmt
    private static let calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        return cal
    }()
    private static let midnight = Date(timeIntervalSinceReferenceDate: 0)

    private func date(_ minutes: Int) -> Date {
        Self.midnight.addingTimeInterval(TimeInterval(minutes * 60))
    }
    private func minutes(_ date: Date) -> Int {
        let c = Self.calendar.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    private var startBinding: Binding<Date> {
        Binding(
            get: { date(interval.start) },
            set: { d in
                let m = minutes(d)
                guard m != interval.start else { return }
                interval = ScheduleInterval(start: min(m, interval.end - 1), end: interval.end)
            }
        )
    }
    private var endBinding: Binding<Date> {
        Binding(
            get: { date(interval.end % kDay) },
            set: { d in
                var m = minutes(d)
                if m == 0 { m = kDay } // midnight as an end means end of day
                guard m != interval.end else { return }
                interval = ScheduleInterval(start: interval.start, end: max(m, interval.start + 1))
            }
        )
    }

    private var durationLabel: String {
        let mins = interval.end - interval.start
        let h = mins / 60, m = mins % 60
        if m == 0 { return "\(h)h" }
        if h == 0 { return "\(m)m" }
        return "\(h)h \(m)m"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Starts", selection: startBinding, displayedComponents: .hourAndMinute)
                    DatePicker("Ends", selection: endBinding, displayedComponents: .hourAndMinute)
                } header: {
                    Text("Sending window · \(durationLabel)")
                } footer: {
                    Text("Sends spread across this window. An end of 12:00 AM means the end of the day.")
                }
                .environment(\.timeZone, Self.utc)
                .environment(\.calendar, Self.calendar)
                Section {
                    Button(role: .destructive) { confirmRemove = true } label: {
                        HStack { Spacer(); Text("Remove window"); Spacer() }
                    }
                }
            }
            .navigationTitle(dayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone).fontWeight(.semibold)
                }
            }
            .confirmationDialog("Remove this window?", isPresented: $confirmRemove, titleVisibility: .visible) {
                Button("Remove window", role: .destructive, action: onDelete)
            } message: {
                Text("Nothing is saved until you tap Save on the schedule.")
            }
        }
    }
}

private struct BlockDrag {
    let day: Int
    let idx: Int
    let orig: ScheduleInterval
}

private extension View {
    @ViewBuilder
    func conditionalGesture<G: Gesture>(_ enabled: Bool, _ gesture: G) -> some View {
        if enabled { self.gesture(gesture) } else { self }
    }
}

// MARK: - Interval math

private func clampF(_ n: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { max(lo, min(hi, n)) }
private func snap(_ n: Int) -> Int { Int((Double(n) / Double(kSnap)).rounded()) * kSnap }
private func clampInt(_ n: Int, _ lo: Int, _ hi: Int) -> Int { max(lo, min(hi, n)) }

private func fmt(_ min: Int) -> String {
    let h = (min / 60) % 24
    let m = min % 60
    let ampm = h < 12 ? "a" : "p"
    let h12 = h % 12 == 0 ? 12 : h % 12
    return m == 0 ? "\(h12)\(ampm)" : "\(h12):\(String(format: "%02d", m))\(ampm)"
}

private func longTime(_ min: Int) -> String {
    let h = (min / 60) % 24
    let m = min % 60
    let h12 = h % 12 == 0 ? 12 : h % 12
    return "\(h12):\(String(format: "%02d", m)) \(h < 12 ? "AM" : "PM")"
}

private func spoken(_ min: Int) -> String {
    min >= kDay ? "end of day" : longTime(min)
}

/// Sorts and coalesces overlapping or touching windows within one day.
private func merge(_ ivs: [ScheduleInterval]) -> [ScheduleInterval] {
    let sorted = ivs.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
    var out: [ScheduleInterval] = []
    for iv in sorted {
        if var last = out.last, iv.start <= last.end {
            last.end = max(last.end, iv.end)
            out[out.count - 1] = last
        } else {
            out.append(iv)
        }
    }
    return out
}

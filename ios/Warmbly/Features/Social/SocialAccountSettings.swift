import Foundation
import SwiftUI

/// Reads a social account as `social.Account` serves it (internal/app/social/accounts.go); days are ISO weekdays, Monday 1 to Sunday 7.
enum SocialAccountFacts {
    static let actionOrder = ["invite", "message", "inmail", "voice_note", "profile_visit", "follow", "like_post", "comment_post",
                              "endorse", "withdraw_invite", "search"]
    private static let actionNames = ["invite": "Invites", "message": "Messages", "inmail": "InMail", "voice_note": "Voice notes",
                                      "profile_visit": "Profile visits", "follow": "Follows", "like_post": "Likes", "comment_post": "Comments",
                                      "endorse": "Endorsements", "withdraw_invite": "Withdrawals", "search": "Searches"]
    private static let channelNames = ["linkedin": "LinkedIn", "instagram": "Instagram", "telegram": "Telegram", "facebook": "Facebook",
                                       "whatsapp": "WhatsApp"]

    static func actionName(_ action: String) -> String { actionNames[action] ?? action.workspaceLabel }
    static func channelName(_ channel: String) -> String { channelNames[channel] ?? (channel.isEmpty ? "The network" : channel.workspaceLabel) }

    /// Known actions first in the dashboard's order, then the rest alphabetically.
    static func ordered(_ keys: some Sequence<String>) -> [String] {
        Set(keys).sorted { a, b in
            let ia = actionOrder.firstIndex(of: a) ?? actionOrder.count, ib = actionOrder.firstIndex(of: b) ?? actionOrder.count
            return ia == ib ? a < b : ia < ib
        }
    }

    /// A whole number the server sent; nil when absent, null or not whole, so zero never stands in for missing.
    static func whole(_ value: WorkspaceValue?) -> Int? { PreciseIntegerState(value).value }

    static func statusLabel(_ status: String, channel: String) -> String {
        switch status {
        case "active": "Active"
        case "paused": "Paused"
        case "connecting": "Connecting"
        case "reconnect_required": "Sign-in needed"
        case "restricted": "Restricted by \(channelName(channel))"
        case "disconnected": "Disconnected"
        case "removed": "Removed"
        case "": "Not reported"
        default: status.workspaceLabel
        }
    }

    static func statusSymbol(_ status: String) -> String {
        switch status {
        case "active": "checkmark.circle"
        case "paused": "pause.circle"
        case "connecting": "arrow.triangle.2.circlepath"
        case "reconnect_required", "disconnected": "exclamationmark.triangle"
        case "restricted": "hand.raised"
        case "removed": "minus.circle"
        default: "person.crop.circle"
        }
    }

    static func needsSignIn(_ status: String) -> Bool { ["reconnect_required", "disconnected"].contains(status) }
    static func canPause(_ status: String) -> Bool { ["active", "connecting"].contains(status) }
    static func canResume(_ status: String) -> Bool { status == "paused" }
    static func invitesPaused(_ account: WorkspaceDocument) -> Bool {
        account.text("channel") == "linkedin" && account.text("status") == "active" && !account.text("invite_pause").isEmpty
    }

    /// ISO weekdays in this device's week order.
    static var localWeek: [Int] {
        let first = Calendar.current.firstWeekday
        return (0..<7).map { offset in
            let gregorian = (first - 1 + offset) % 7 + 1
            return gregorian == 1 ? 7 : gregorian - 1
        }
    }

    static func weekdayName(_ iso: Int, short: Bool = false) -> String {
        let symbols = short ? Calendar.current.shortStandaloneWeekdaySymbols : Calendar.current.standaloneWeekdaySymbols
        return symbols[((iso % 7) + 7) % 7]
    }

    /// Saved days split into ISO weekdays and anything else, which is kept as its text.
    static func days(_ hours: WorkspaceDocument) -> (known: Set<Int>, unreadable: [String]) {
        var known: Set<Int> = [], unreadable: [String] = []
        for value in hours["days"]?.items ?? [] {
            if let day = whole(value), (1...7).contains(day) { known.insert(day) } else { unreadable.append(value.text.isEmpty ? "?" : value.text) }
        }
        return (known, unreadable)
    }

    static func daySpan(_ days: Set<Int>) -> String {
        if days.count == 7 { return "Every day" }
        if days == [1, 2, 3, 4, 5] { return "Weekdays" }
        if days.isEmpty { return "No days" }
        return localWeek.filter(days.contains).map { weekdayName($0, short: true) }.joined(separator: ", ")
    }

    static func hoursSummary(_ hours: WorkspaceDocument) -> String {
        guard !hours.isEmpty else { return "Any time" }
        let read = days(hours)
        let extra = read.unreadable.isEmpty ? "" : " (and unreadable days \(read.unreadable.joined(separator: ", ")))"
        return "\(daySpan(read.known)), \(hours.text("start", "?")) to \(hours.text("end", "?"))\(extra)"
    }

    /// `HH:mm` on a 24-hour clock, as GraphKit takes it.
    static func clock(_ value: String) -> (hour: Int, minute: Int)? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isASCII) }),
              let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return (hour, minute)
    }

    /// A `yyyy-MM-dd` day as a date, read and shown in UTC so it never shifts a day.
    static func day(_ text: String) -> String {
        guard let date = try? Date(text, strategy: .iso8601.year().month().day()) else { return text }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt))
    }

    static func warmupSummary(_ account: WorkspaceDocument) -> String {
        guard case .object(let warmup)? = account["warmup"] else { return "Not reported" }
        guard warmup.flag("enabled") else { return "Off" }
        var text = whole(warmup["percent"]).map { "\($0)% of limits" } ?? "On"
        let ends = warmup.text("ends_on")
        if !ends.isEmpty { text += ", full limits on \(day(ends))" }
        return text
    }
}

/// An account's use against its limits, health and capabilities, mirroring the dashboard's account drawer.
struct SocialAccountActivity: View {
    let account: WorkspaceDocument

    private var usage: [String: WorkspaceDocument] {
        Dictionary(account.rows("usage").map { ($0.text("action"), $0) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        let channel = account.text("channel")
        let linkedin = channel == "linkedin"
        let actions = SocialAccountFacts.ordered(Array(account.object("limits").keys) + Array(account.object("limit_ceilings").keys)
                                                 + Array(usage.keys).filter { !$0.isEmpty })
        Section {
            if actions.isEmpty {
                Text("No limits or use reported for this account yet.").foregroundStyle(.secondary)
            }
            ForEach(actions, id: \.self) { action in
                SocialUsageRow(action: action, usage: usage[action], dailyLimit: SocialAccountFacts.whole(account.object("limits")[action]),
                               weeklyLimit: SocialAccountFacts.whole(account.object("weekly_limits")[action]))
            }
        } header: {
            Text("Today and this week")
        }
        let capabilities = account.object("capabilities")
        let unsupported = SocialAccountFacts.ordered(capabilities.keys).filter { capabilities[$0]?.record["supported"] == .bool(false) }
        if !unsupported.isEmpty {
            Section {
                ForEach(unsupported, id: \.self) { action in
                    let reason = capabilities.object(action).text("reason")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(SocialAccountFacts.actionName(action))
                        if !reason.isEmpty { Text(reason).font(.footnote).foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Not available on this account")
            } footer: {
                Text("Campaign steps that need these skip contacts on this account.")
            }
        }
        if case .object(let voice)? = account["voice"], case .bool(let available)? = voice["available"] {
            Section("Voice") {
                Text(available
                     ? "This account has a voice, so voice note steps can send a written script spoken in it."
                     : "This account has no voice yet. Voice note steps send recordings only; a written script needs a voice set up in GraphKit.")
                    .font(.subheadline)
            }
        }
        Section("Health") {
            LabeledContent("Status", value: SocialAccountFacts.statusLabel(account.text("status"), channel: channel))
            if linkedin, let pending = SocialAccountFacts.whole(account["pending_invites"]) {
                LabeledContent("Invites waiting for an answer", value: pending.formatted())
            }
            if linkedin, !SocialAccountFacts.invitesPaused(account), let rate = Double(account["acceptance_rate"]?.text ?? "") {
                LabeledContent("Invites accepted", value: (rate <= 1 ? rate : rate / 100).formatted(.percent.precision(.fractionLength(0...1))))
            }
            if linkedin, case .object(let credits)? = account["inmail_credits"] {
                LabeledContent("InMail credits", value: Self.credits(credits))
            }
            LabeledContent("Warmup", value: SocialAccountFacts.warmupSummary(account))
            LabeledContent("Working hours", value: SocialAccountFacts.hoursSummary(account.object("working_hours")))
            LabeledContent("Time zone", value: account.text("timezone", "Not set").replacingOccurrences(of: "_", with: " "))
            if linkedin, let days = SocialAccountFacts.whole(account["withdraw_invites_after_days"]) {
                LabeledContent("Withdraw unanswered invites", value: "After \(days.formatted()) \(days == 1 ? "day" : "days")")
            }
        }
    }

    private static func credits(_ credits: WorkspaceDocument) -> String {
        let parts = [("sales_navigator", "Sales Navigator"), ("recruiter", "Recruiter"), ("classic", "Premium")].compactMap { key, label in
            SocialAccountFacts.whole(credits[key]).map { "\($0.formatted()) \(label)" }
        }
        return parts.isEmpty ? "None reported" : parts.joined(separator: ", ")
    }
}

/// One action's count against its limits; a count or limit the server didn't send is said so, never shown as zero.
private struct SocialUsageRow: View {
    let action: String
    let usage: WorkspaceDocument?
    let dailyLimit: Int?
    let weeklyLimit: Int?

    var body: some View {
        let today = usage.flatMap { SocialAccountFacts.whole($0["today"]) }
        let daily = usage.flatMap { SocialAccountFacts.whole($0["daily_limit"]) } ?? dailyLimit
        let week = usage.flatMap { SocialAccountFacts.whole($0["week"]) }
        let weekly = usage.flatMap { SocialAccountFacts.whole($0["weekly_limit"]) } ?? weeklyLimit
        let full = (today ?? 0) >= (daily ?? Int.max) && (daily ?? 0) > 0
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(SocialAccountFacts.actionName(action))
                Spacer(minLength: 8)
                Text(Self.line(today, daily, period: "today", every: "a day"))
                    .monospacedDigit()
                    .foregroundStyle(full ? WTheme.warning : Color.secondary)
                    .multilineTextAlignment(.trailing)
            }
            if let today, let daily, daily > 0 {
                ProgressView(value: Double(min(today, daily)), total: Double(daily)).tint(today >= daily ? WTheme.warning : WTheme.accent)
            }
            if week != nil || weekly != nil {
                Text(Self.line(week, weekly, period: "this week", every: "a week")).font(.footnote).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SocialAccountFacts.actionName(action))
        .accessibilityValue([Self.line(today, daily, period: "today", every: "a day"),
                             week != nil || weekly != nil ? Self.line(week, weekly, period: "this week", every: "a week") : nil]
            .compactMap { $0 }.joined(separator: ". "))
    }

    private static func line(_ count: Int?, _ limit: Int?, period: String, every: String) -> String {
        switch (count, limit) {
        case let (count?, 0?): "\(count.formatted()) \(period), limit 0 (off)"
        case let (count?, limit?): "\(count.formatted()) of \(limit.formatted()) \(period)"
        case let (count?, nil): "\(count.formatted()) \(period), no limit reported"
        case let (nil, limit?): "No use reported \(period), limit \(limit.formatted()) \(every)"
        case (nil, nil): "Nothing reported \(period)"
        }
    }
}

/// An account's limits, hours, time zone, invite withdrawal and warmup; sends only changes, after rereading so nobody's newer value or lowered ceiling is overwritten.
struct SocialAccountEditor: View {
    @Environment(AppEnvironment.self) private var env
    let saved: () -> Void
    /// The account as last read; a save that finds it changed replaces it here and keeps the edits.
    @State private var base: WorkspaceDocument
    @State private var limitEdits: [String: Int] = [:]
    @State private var weeklyEdits: [String: Int] = [:]
    @State private var hours: Hours?
    @State private var timezone: String?
    @State private var withdraw: Int?
    @State private var warmup: Warmup?
    /// The server the account was read from; a save never goes to another.
    @State private var origin = APIClient.originKey()

    struct Hours: Equatable {
        var days: Set<Int>
        var unreadable: [String]
        var start: String
        var end: String
    }

    /// A warmup change; read back carries no weeks or start, so an unset one takes GraphKit's default.
    struct Warmup: Equatable {
        var enabled: Bool
        var weeks: Int?
        var startPercent: Int?
    }

    static let withdrawRange = 1...90
    static let warmupWeeks = 1...12
    static let warmupPercent = 0...100

    init(account: WorkspaceDocument, saved: @escaping () -> Void) {
        self.saved = saved
        _base = State(initialValue: account)
    }

    private var name: String { base.displayTitle.isEmpty ? "this account" : base.displayTitle }
    private var channel: String { base.text("channel") }
    private var linkedin: Bool { channel == "linkedin" }
    private var canEdit: Bool { env.session.canAct(.manageEmails) }

    private func ceiling(_ key: String, _ action: String, in account: WorkspaceDocument? = nil) -> Int? {
        SocialAccountFacts.whole((account ?? base).object(key)[action])
    }

    private var baseHours: Hours? {
        let saved = base.object("working_hours")
        guard !saved.isEmpty else { return nil }
        let read = SocialAccountFacts.days(saved)
        return Hours(days: read.known, unreadable: read.unreadable, start: saved.text("start"), end: saved.text("end"))
    }

    private var shownHours: Hours? { hours ?? baseHours }
    private var shownTimezone: String { timezone ?? base.text("timezone") }

    var body: some View {
        WorkspaceEditor("Account settings", valid: canEdit && !changes.isEmpty && problems.isEmpty, confirmation: confirmation) {
            try await save()
        } content: {
            if !canEdit {
                Section {
                    Text(env.session.workspaceWritable
                         ? "Your role can view these settings but not change them."
                         : "This workspace is paused by its reseller, so account settings can't be changed right now.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            limits("Daily limits", key: "limits", ceilings: "limit_ceilings", per: "per day", edits: $limitEdits)
            limits("Weekly limits", key: "weekly_limits", ceilings: "weekly_limit_ceilings", per: "per week", edits: $weeklyEdits)
            hoursSection
            if linkedin { invitesSection }
            warmupSection
            if !problems.isEmpty {
                Section("Fix before saving") {
                    ForEach(problems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    }
                }
            }
        }
    }

    // MARK: Limits

    @ViewBuilder
    private func limits(_ title: String, key: String, ceilings: String, per: String, edits: Binding<[String: Int]>) -> some View {
        let saved = base.object(key)
        let actions = SocialAccountFacts.ordered(Array(saved.keys) + Array(base.object(ceilings).keys))
        if !actions.isEmpty {
            Section {
                ForEach(actions, id: \.self) { action in
                    let label = "\(SocialAccountFacts.actionName(action)) \(per)"
                    if let cap = ceiling(ceilings, action) {
                        PreciseIntegerField(
                            title: label,
                            state: edits.wrappedValue[action].map(PreciseIntegerState.whole) ?? PreciseIntegerState(saved[action]),
                            range: 0...max(cap, 0),
                            format: { "\($0.formatted()) of \(cap.formatted())" },
                            note: "Up to \(cap.formatted()) for this account. 0 stops this action.",
                            disabled: !canEdit
                        ) { value in
                            guard let value else { return }
                            edits.wrappedValue[action] = value == SocialAccountFacts.whole(saved[action]) ? nil : value
                        }
                    } else {
                        LabeledContent(label, value: SocialAccountFacts.whole(saved[action])?.formatted() ?? saved[action]?.text ?? "Not set")
                    }
                }
            } header: {
                Text(title)
            } footer: {
                if actions.contains(where: { ceiling(ceilings, $0) == nil }) {
                    Text("A limit with no maximum reported for this account can't be changed here.")
                } else {
                    Text("Each limit is capped at what \(SocialAccountFacts.channelName(channel)) tolerates for this account.")
                }
            }
        }
    }

    // MARK: Working hours

    @ViewBuilder
    private var hoursSection: some View {
        Section {
            if let current = shownHours {
                ForEach(SocialAccountFacts.localWeek, id: \.self) { day in
                    Toggle(SocialAccountFacts.weekdayName(day), isOn: Binding(
                        get: { current.days.contains(day) },
                        set: { on in editHours { draft in if on { _ = draft.days.insert(day) } else { _ = draft.days.remove(day) } } }
                    ))
                    .tint(WTheme.accent)
                }
                if !current.unreadable.isEmpty {
                    Label("Saved days Warmbly can't read: \(current.unreadable.joined(separator: ", ")).", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                    Button("Remove unreadable days") { editHours { $0.unreadable = [] } }.disabled(!canEdit)
                }
                time("Start", current.start, \.start)
                time("End", current.end, \.end)
                if hours != nil {
                    Button("Keep the saved working hours", systemImage: "arrow.uturn.backward") { hours = nil }
                }
            } else {
                Text("Runs at any time of day.").foregroundStyle(.secondary)
                Button("Set working hours", systemImage: "clock") {
                    hours = Hours(days: [1, 2, 3, 4, 5], unreadable: [], start: "09:00", end: "17:00")
                }
                .disabled(!canEdit)
            }
            NavigationLink {
                SocialTimeZoneList(selection: Binding(get: { shownTimezone }, set: { zone in
                    timezone = zone == base.text("timezone") ? nil : zone
                }))
            } label: {
                LabeledContent("Time zone") {
                    HStack(spacing: 6) {
                        if !shownTimezone.isEmpty && TimeZone(identifier: shownTimezone) == nil {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WTheme.negative).accessibilityHidden(true)
                        }
                        Text(shownTimezone.isEmpty ? "Not set" : shownTimezone.replacingOccurrences(of: "_", with: " "))
                    }
                }
            }
            .disabled(!canEdit)
        } header: {
            Text("Working hours")
        } footer: {
            Text("Actions run only on these days and between these times, in the account's time zone.")
        }
    }

    @ViewBuilder
    private func time(_ title: String, _ value: String, _ key: WritableKeyPath<Hours, String>) -> some View {
        DatePicker(title, selection: Binding(
            get: { Self.date(value) ?? Self.date("00:00") ?? Date(timeIntervalSince1970: 0) },
            set: { date in editHours { $0[keyPath: key] = Self.clockText(date) } }
        ), displayedComponents: .hourAndMinute)
        .environment(\.timeZone, .gmt)
        .disabled(!canEdit)
        if SocialAccountFacts.clock(value) == nil {
            Text("Saved \(title.lowercased()) “\(value.isEmpty ? "missing" : value)” isn't a time Warmbly can read. Choose one.")
                .font(.footnote).foregroundStyle(WTheme.negative)
        }
    }

    /// Edits start from what is shown; a draft back to the saved hours is no change.
    private func editHours(_ change: (inout Hours) -> Void) {
        guard var next = shownHours else { return }
        change(&next)
        hours = next == baseHours ? nil : next
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private static func date(_ text: String) -> Date? {
        guard let clock = SocialAccountFacts.clock(text) else { return nil }
        return utcCalendar.date(from: DateComponents(year: 2000, month: 1, day: 1, hour: clock.hour, minute: clock.minute))
    }

    private static func clockText(_ date: Date) -> String {
        let parts = utcCalendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    // MARK: Invites and warmup

    private var invitesSection: some View {
        Section {
            PreciseIntegerField(
                title: "Withdraw unanswered invites after",
                state: withdraw.map(PreciseIntegerState.whole) ?? PreciseIntegerState(base["withdraw_invites_after_days"]),
                range: Self.withdrawRange, unit: "days",
                format: { "\($0.formatted()) \($0 == 1 ? "day" : "days")" },
                steps: [1, 7],
                note: "Pending invites count against LinkedIn's limits, so old ones are withdrawn after this long.",
                disabled: !canEdit
            ) { value in
                guard let value else { return }
                withdraw = value == SocialAccountFacts.whole(base["withdraw_invites_after_days"]) ? nil : value
            }
        } header: {
            Text("Invites")
        }
    }

    @ViewBuilder
    private var warmupSection: some View {
        Section {
            LabeledContent("Now", value: SocialAccountFacts.warmupSummary(base))
            if let draft = warmup {
                Toggle("Warm up this account", isOn: Binding(get: { draft.enabled }, set: { warmup?.enabled = $0 })).tint(WTheme.accent)
                if draft.enabled {
                    PreciseIntegerField(title: "Weeks to full limits", state: PreciseIntegerState(draft.weeks), range: Self.warmupWeeks, unit: "weeks",
                                        unsetLabel: "GraphKit default", steps: [1], allowsUnset: true, disabled: !canEdit) { warmup?.weeks = $0 }
                    PreciseIntegerField(title: "Starting share of limits", state: PreciseIntegerState(draft.startPercent), range: Self.warmupPercent,
                                        format: { "\($0)%" }, unsetLabel: "GraphKit default", steps: [1, 10], allowsUnset: true,
                                        disabled: !canEdit) { warmup?.startPercent = $0 }
                }
                Button("Keep the current warmup", systemImage: "arrow.uturn.backward") { warmup = nil }
            } else {
                Button("Change warmup", systemImage: "chart.line.uptrend.xyaxis") {
                    warmup = Warmup(enabled: true, weeks: nil, startPercent: nil)
                }
                .disabled(!canEdit)
            }
        } header: {
            Text("Warmup")
        } footer: {
            Text(warmup?.enabled == false
                 ? "Turning warmup off applies the full limits right away."
                 : "Saving a warmup starts its ramp again from today. Other settings never change it.")
        }
    }

    // MARK: Review and save

    private func shown(_ value: Int?) -> String { value?.formatted() ?? "not set" }

    private var changes: [String] {
        var out: [String] = []
        for (key, per, edits) in [("limits", "a day", limitEdits), ("weekly_limits", "a week", weeklyEdits)] {
            for action in SocialAccountFacts.ordered(edits.keys) {
                out.append("\(SocialAccountFacts.actionName(action)) \(per): \(shown(SocialAccountFacts.whole(base.object(key)[action]))) → \(shown(edits[action]))")
            }
        }
        if let hours {
            let new = "\(SocialAccountFacts.daySpan(hours.days)), \(hours.start) to \(hours.end)"
            out.append("Working hours: \(SocialAccountFacts.hoursSummary(base.object("working_hours"))) → \(new)")
        }
        if let timezone { out.append("Time zone: \(base.text("timezone", "not set")) → \(timezone)") }
        if let withdraw {
            out.append("Withdraw invites after: \(shown(SocialAccountFacts.whole(base["withdraw_invites_after_days"]))) → \(withdraw) days")
        }
        if let warmup {
            if warmup.enabled {
                let weeks = warmup.weeks.map { "\($0) weeks" } ?? "GraphKit's default length"
                let start = warmup.startPercent.map { "\($0)%" } ?? "GraphKit's default share"
                out.append("Warmup: restarts today at \(start), reaching full limits over \(weeks)")
            } else {
                out.append("Warmup: off, full limits right away")
            }
        }
        return out
    }

    private var confirmation: String {
        var lines = ["Save \(changes.count == 1 ? "this change" : "these \(changes.count) changes") to \(name)?"]
        lines += changes.map { "• " + $0 }
        let status = base.text("status")
        if status == "paused" { lines.append("The account is paused, so these apply once it resumes.") }
        if SocialAccountFacts.needsSignIn(status) || status == "restricted" {
            lines.append("Nothing runs on this account until it is \(status == "restricted" ? "no longer restricted" : "signed in again").")
        }
        return lines.joined(separator: "\n")
    }

    /// What blocks Save, checked against `account`'s ceilings (the fresh copy during a save).
    private func problems(against account: WorkspaceDocument) -> [String] {
        var out: [String] = []
        for (edits, ceilings, per) in [(limitEdits, "limit_ceilings", "per day"), (weeklyEdits, "weekly_limit_ceilings", "per week")] {
            for action in SocialAccountFacts.ordered(edits.keys) {
                let label = "\(SocialAccountFacts.actionName(action)) \(per)"
                guard let value = edits[action] else { continue }
                guard let cap = ceiling(ceilings, action, in: account) else {
                    out.append("\(label) has no maximum on this account now, so it can't be changed.")
                    continue
                }
                if value < 0 || value > cap { out.append("\(label) has to be between 0 and \(cap.formatted()).") }
            }
        }
        if let hours {
            if hours.days.isEmpty { out.append("Choose at least one working day.") }
            if !hours.unreadable.isEmpty { out.append("Remove the saved days Warmbly can't read before changing working hours.") }
            if let start = SocialAccountFacts.clock(hours.start), let end = SocialAccountFacts.clock(hours.end) {
                if (start.hour, start.minute) >= (end.hour, end.minute) { out.append("The end of the working hours has to be later than the start.") }
            } else {
                out.append("Choose a start and an end time for the working hours.")
            }
            if TimeZone(identifier: shownTimezone) == nil { out.append("Choose a valid time zone for the working hours.") }
        }
        if let timezone, TimeZone(identifier: timezone) == nil { out.append("Choose a valid time zone.") }
        if let withdraw {
            if !linkedin { out.append("Only LinkedIn accounts withdraw invites.") }
            if !Self.withdrawRange.contains(withdraw) { out.append("Withdraw invites after \(PreciseInteger.span(Self.withdrawRange, unit: "days")).") }
        }
        if let warmup, warmup.enabled {
            if let weeks = warmup.weeks, !Self.warmupWeeks.contains(weeks) { out.append("A warmup lasts \(PreciseInteger.span(Self.warmupWeeks, unit: "weeks")).") }
            if let start = warmup.startPercent, !Self.warmupPercent.contains(start) { out.append("A warmup starts between 0 and 100% of the limits.") }
        }
        return out
    }

    private var problems: [String] { problems(against: base) }

    /// Only the fields the member changed; saved working hours keep any keys this editor doesn't model.
    private var patch: WorkspaceDocument {
        var body: WorkspaceDocument = [:]
        if !limitEdits.isEmpty { body["limits"] = .object(limitEdits.mapValues(WorkspaceValue.integer)) }
        if !weeklyEdits.isEmpty { body["weekly_limits"] = .object(weeklyEdits.mapValues(WorkspaceValue.integer)) }
        if let hours {
            var saved = base.object("working_hours")
            saved["days"] = .array(hours.days.sorted().map(WorkspaceValue.integer))
            saved["start"] = .string(hours.start)
            saved["end"] = .string(hours.end)
            body["working_hours"] = .object(saved)
        }
        if let timezone { body["timezone"] = .string(timezone) }
        if let withdraw { body["withdraw_invites_after_days"] = .integer(withdraw) }
        if let warmup {
            var input: WorkspaceDocument = ["enabled": .bool(warmup.enabled)]
            if warmup.enabled {
                if let weeks = warmup.weeks { input["weeks"] = .integer(weeks) }
                if let start = warmup.startPercent { input["start_percent"] = .integer(start) }
            }
            body["warmup"] = .object(input)
        }
        return body
    }

    /// Edited fields someone else changed since `base` was read, by name.
    private func conflicts(with fresh: WorkspaceDocument) -> [String] {
        var out: [String] = []
        for (key, ceilings, per, edits) in [("limits", "limit_ceilings", "per day", limitEdits), ("weekly_limits", "weekly_limit_ceilings", "per week", weeklyEdits)] {
            for action in SocialAccountFacts.ordered(edits.keys)
            where fresh.object(key)[action] != base.object(key)[action] || fresh.object(ceilings)[action] != base.object(ceilings)[action] {
                out.append("\(SocialAccountFacts.actionName(action)) \(per)")
            }
        }
        if hours != nil, fresh["working_hours"] != base["working_hours"] { out.append("Working hours") }
        if (timezone != nil || hours != nil), fresh["timezone"] != base["timezone"] { out.append("Time zone") }
        if withdraw != nil, fresh["withdraw_invites_after_days"] != base["withdraw_invites_after_days"] { out.append("Invite withdrawal") }
        let warmupState = { (account: WorkspaceDocument) in account.object("warmup").only(["enabled", "ends_on"]) }
        if warmup != nil, warmupState(fresh) != warmupState(base) { out.append("Warmup") }
        return out
    }

    /// Drops edits that now match what the server holds.
    private func rebase(_ fresh: WorkspaceDocument) {
        base = fresh
        limitEdits = limitEdits.filter { SocialAccountFacts.whole(fresh.object("limits")[$0.key]) != $0.value }
        weeklyEdits = weeklyEdits.filter { SocialAccountFacts.whole(fresh.object("weekly_limits")[$0.key]) != $0.value }
        if hours == baseHours { hours = nil }
        if timezone == fresh.text("timezone") { timezone = nil }
        if withdraw == SocialAccountFacts.whole(fresh["withdraw_invites_after_days"]) { withdraw = nil }
    }

    private func save() async throws {
        let id = base.recordID
        let accessIssue = env.session.workspaceWritable
            ? "Your role can't change social accounts in this workspace, so nothing was saved."
            : "This workspace is paused by its reseller, so nothing was saved."
        guard env.session.canAct(.manageEmails) else { throw WorkspaceIssue(accessIssue) }
        guard origin == APIClient.originKey() else { throw WorkspaceIssue("The app now points at another server, so nothing was saved.") }
        let body = patch
        guard !body.isEmpty, !id.isEmpty else { return }
        let fresh: WorkspaceDocument = try await env.api.get("social/accounts/\(id)")
        guard fresh.recordID == id, fresh.text("channel") == channel else {
            throw WorkspaceIssue("This account couldn't be confirmed, so nothing was saved.")
        }
        guard fresh.text("status") != "removed" else { throw WorkspaceIssue("This account was removed, so nothing was saved.") }
        let changed = conflicts(with: fresh)
        if !changed.isEmpty {
            rebase(fresh)
            throw WorkspaceIssue("\(changed.joined(separator: ", ")) changed since you opened this, so nothing was saved. The latest values are shown with your other edits kept. Review them and save again.")
        }
        let refused = problems(against: fresh)
        if !refused.isEmpty {
            rebase(fresh)
            throw WorkspaceIssue(refused.joined(separator: " "))
        }
        guard env.session.canAct(.manageEmails) else { throw WorkspaceIssue(accessIssue) }
        guard origin == APIClient.originKey() else { throw WorkspaceIssue("The app now points at another server, so nothing was saved.") }
        try await env.api.change(.patch, "social/accounts/\(id)", body)
        saved()
    }
}

/// Every time zone the device knows, searchable; a saved one it doesn't know stays visible and flagged.
private struct SocialTimeZoneList: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String
    @State private var search = ""

    private var zones: [String] {
        let all = ["UTC"] + TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" }
        return search.isEmpty ? all : all.filter { $0.replacingOccurrences(of: "_", with: " ").localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        List {
            if !selection.isEmpty && TimeZone(identifier: selection) == nil {
                Section {
                    Label("Saved: \(selection). This isn't a time zone Warmbly recognises, so choose another before changing working hours.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                }
            }
            ForEach(zones, id: \.self) { zone in
                Button {
                    selection = zone
                    dismiss()
                } label: {
                    HStack {
                        Text(zone.replacingOccurrences(of: "_", with: " ")).foregroundStyle(WTheme.ink)
                        Spacer()
                        if zone == selection { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep).accessibilityHidden(true) }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(zone == selection ? .isSelected : [])
            }
        }
        .searchable(text: $search, prompt: "Search time zones")
        .navigationTitle("Time zone")
        .navigationBarTitleDisplayMode(.inline)
    }
}

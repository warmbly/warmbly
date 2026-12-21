import SwiftUI

/// Who decides a mailbox's warmup settings and lifecycle.
enum MailboxWarmupOwner: Equatable {
    case local, cloud, unknown
    /// Enrolled, but Cloud enrollment, removal or its credential is still settling, so nothing is offered or sent.
    case settling
}

/// The warmup fields one review covers; a save is refused when the stored row no longer matches it.
struct MailboxWarmupSnapshot: Equatable {
    var mode: String
    var base: Int
    var increase: Int
    var max: Int
    var replyRate: Int
    var start: Int?
    var end: Int?
    var days: Int

    init(_ account: EmailAccount) {
        mode = account.warmupVolumeMode ?? "auto"
        base = account.warmupBase ?? 0
        increase = account.warmupIncrease ?? 0
        max = account.warmupMax ?? 0
        replyRate = account.warmupReplyRate ?? 0
        start = MailboxWarmupSchedule.minutes(account.warmupStartTime)
        end = MailboxWarmupSchedule.minutes(account.warmupEndTime)
        days = account.warmupDays ?? 0
    }
}

/// Clock and day rules the scheduler uses: "HH:MM" in the mailbox's clock, a Monday-indexed day mask.
enum MailboxWarmupSchedule {
    static let defaultStart = 8 * 60
    static let defaultEnd = 20 * 60
    static let everyDay = 127
    static let weekdays = 31

    struct Day: Hashable {
        var short: String
        var name: String
        var bit: Int
    }

    /// Monday is bit 0 and Sunday bit 6, the mask every weekday field on the server uses.
    static let days: [Day] = [
        Day(short: "Mon", name: "Monday", bit: 0), Day(short: "Tue", name: "Tuesday", bit: 1),
        Day(short: "Wed", name: "Wednesday", bit: 2), Day(short: "Thu", name: "Thursday", bit: 3),
        Day(short: "Fri", name: "Friday", bit: 4), Day(short: "Sat", name: "Saturday", bit: 5),
        Day(short: "Sun", name: "Sunday", bit: 6),
    ]

    /// Reads "HH:MM" or "HH:MM:SS"; nil when it can't be read.
    static func minutes(_ raw: String?) -> Int? {
        let parts = (raw ?? "").trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count >= 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return hour * 60 + minute
    }

    static func text(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    static func label(_ mask: Int) -> String {
        switch mask & everyDay {
        case everyDay: return "Every day"
        case weekdays: return "Monday to Friday"
        case 96: return "Saturday and Sunday"
        case 0: return "No days"
        default: return days.filter { mask & (1 << $0.bit) != 0 }.map(\.short).joined(separator: ", ")
        }
    }

    /// A fixed UTC reference day, so a picked time is exactly the minutes chosen whatever the device zone.
    static let utc = TimeZone(identifier: "UTC") ?? .current

    static func date(_ minutes: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: TimeInterval(minutes * 60))
    }

    static func minutes(of date: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }

    /// Reply rate as the scheduler aims it: 0 is off, anything below 50% aims at 50%.
    static func replyTarget(_ setting: Int) -> Int {
        setting <= 0 ? 0 : Swift.min(Swift.max(setting, 50), 100)
    }
}

// MARK: - Section

/// What runs for this mailbox's warmup and what takes effect, with one reviewed editor for changes.
struct MailboxWarmupSettingsSection: View {
    let store: MailboxDetailStore
    let canManage: Bool

    @Environment(AppEnvironment.self) private var env
    @State private var editing = false
    @State private var checking = false

    private var account: EmailAccount { store.account }
    private var owner: MailboxWarmupOwner { store.warmupOwner }
    private var behavior: MailboxSendingBehavior? { store.behavior }

    var body: some View {
        Section {
            if owner == .cloud {
                MailboxNote(text: "Warmbly Cloud keeps these settings. Saving sends them to Cloud, and changes made there show up here. Volume mode, content segment and filing stay with Cloud.", symbol: "cloud")
            } else if owner == .unknown {
                MailboxNote(text: "Checking whether Warmbly Cloud warms this mailbox. Editing waits until that's known, so a change can't reach the wrong place.", tone: .amber, symbol: "questionmark.circle")
            }
            if owner == .settling {
                // Neither this server's copy nor Cloud's is current while ownership moves, so none is shown.
                MailboxNote(text: store.settlingReason ?? "Warmbly Cloud is still settling this mailbox.", tone: .amber, symbol: "hourglass")
                Button {
                    guard !checking else { return }
                    checking = true
                    Task {
                        await store.loadCloud(env.api)
                        await store.loadAccount(env.api)
                        checking = false
                    }
                } label: {
                    Text(checking ? "Checking…" : "Check Warmbly Cloud again").frame(minHeight: 44)
                }
                .disabled(checking)
            } else {
                settingsFacts
            }
        } header: {
            EyebrowLabel("Warmup settings")
        }
        .sheet(isPresented: $editing) {
            MailboxWarmupSettingsSheet(store: store)
        }
    }

    @ViewBuilder
    private var settingsFacts: some View {
        if owner != .cloud {
            MailboxFactRow(label: "Volume", value: (account.warmupVolumeMode ?? "auto") == "manual" ? "Manual" : "Automatic")
        }
        MailboxFactRow(label: "Ramp", value: "\(account.warmupBase ?? 0) to \(account.warmupMax ?? 0) a day, +\(account.warmupIncrease ?? 0) daily")
        MailboxNote(text: effectNote)
        MailboxFactRow(label: "Reply rate", value: replyLabel)
        MailboxFactRow(label: "Window", value: windowLabel)
        MailboxFactRow(label: "Days", value: daysLabel)
        MailboxFactRow(label: "Clock", value: zoneLabel)
        if let overlap = overlapWarning {
            MailboxNote(text: overlap, tone: .amber, symbol: "exclamationmark.triangle")
        }
        if canManage {
            Button {
                editing = true
            } label: {
                Label("Edit warmup settings", systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(OutlineButtonStyle(size: .regular, fullWidth: true))
            .disabled(owner == .unknown || owner == .settling || !store.rowEdited)
            .listRowSeparator(.hidden)
        } else if !env.session.workspaceWritable {
            MailboxNote(text: "Your partner paused this workspace, so its settings are read only.", symbol: "lock")
        }
    }

    private var effectNote: String {
        if owner == .cloud {
            return "Warmbly Cloud runs this ramp from its own pool."
        }
        if (account.warmupVolumeMode ?? "auto") == "manual" {
            return "These numbers apply exactly, campaign or not. Warmup and campaign mail share the minimum gap, so a high maximum leaves fewer slots for a campaign."
        }
        return "Warmbly runs the recommended ramp shown. While a campaign uses this mailbox, warmup gives the campaign the send slots it needs and keeps at least three warmup emails a day."
    }

    private var replyLabel: String {
        // A list row omits the reply rate, so the analytics snapshot stands in until the full row arrives.
        let setting = store.rowEdited ? account.warmupReplyRate ?? 0 : store.analytics?.warmupStatus?.replyRate ?? account.warmupReplyRate ?? 0
        let target = MailboxWarmupSchedule.replyTarget(setting)
        if target == 0 { return "Off" }
        return target == setting ? "\(setting)% of sends" : "\(setting)%, aims at \(target)%"
    }

    private var windowLabel: String {
        let start = MailboxWarmupSchedule.minutes(account.warmupStartTime) ?? MailboxWarmupSchedule.defaultStart
        let end = MailboxWarmupSchedule.minutes(account.warmupEndTime) ?? MailboxWarmupSchedule.defaultEnd
        return "\(MailboxWarmupSchedule.text(start)) to \(MailboxWarmupSchedule.text(end))"
    }

    private var daysLabel: String {
        let mask = account.warmupDays ?? 0
        if mask != 0 { return MailboxWarmupSchedule.label(mask) }
        if owner == .cloud { return "Every day" }
        guard let behavior else { return "Sending-plan days, or every day on a fixed schedule" }
        return behavior.enabled ? "Sending plan: \(MailboxWarmupSchedule.label(behavior.weekdays))" : "Every day (fixed schedule)"
    }

    private var zoneLabel: String {
        let zone = (account.timezone ?? "").trimmingCharacters(in: .whitespaces)
        return zone.isEmpty ? "Workspace timezone" : zone
    }

    private var overlapWarning: String? {
        guard owner != .cloud, let behavior, behavior.enabled else { return nil }
        let start = MailboxWarmupSchedule.minutes(account.warmupStartTime) ?? MailboxWarmupSchedule.defaultStart
        let end = MailboxWarmupSchedule.minutes(account.warmupEndTime) ?? MailboxWarmupSchedule.defaultEnd
        if start >= behavior.workEndMax || end <= behavior.workStartMin {
            return "This window doesn't overlap the sending plan's workday, so warmup has no time to send. Widen it, or switch the plan to a fixed schedule on the Sending tab."
        }
        if (account.warmupDays ?? 0) == 0 || (account.warmupDays ?? 0) & behavior.weekdays != 0 { return nil }
        return "None of these days is a sending-plan day, so warmup has no day to send while the plan is on."
    }
}

// MARK: - Editor

/// Explicit save: nothing is written until Save, and Save refuses a row that changed since it was opened.
struct MailboxWarmupSettingsSheet: View {
    let store: MailboxDetailStore

    private enum DaysChoice: Hashable { case follow, every, custom }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var action = WorkspaceAction()
    @State private var seed: MailboxWarmupSnapshot?
    @State private var owner = MailboxWarmupOwner.unknown
    @State private var mode = "auto"
    @State private var base = 10
    @State private var increase = 1
    @State private var max = 40
    @State private var reply = 0
    @State private var start = MailboxWarmupSchedule.defaultStart
    @State private var end = MailboxWarmupSchedule.defaultEnd
    @State private var daysChoice = DaysChoice.every
    @State private var mask = MailboxWarmupSchedule.everyDay

    private var account: EmailAccount { store.account }
    private var cloud: Bool { owner == .cloud }
    /// Only a settled local or Cloud owner can take a save.
    private var ownerSettled: Bool { owner == .local || owner == .cloud }
    private var rampLocked: Bool { !cloud && mode == "auto" }

    var body: some View {
        NavigationStack {
            Form {
                if let seed, MailboxWarmupSnapshot(account) != seed {
                    Section {
                        MailboxNote(text: "These settings changed elsewhere since you opened them.", tone: .amber, symbol: "arrow.triangle.2.circlepath")
                        Button("Load the latest values") { reseed() }
                            .frame(minHeight: 44)
                    }
                }
                if store.warmupOwner != owner || !ownerSettled {
                    Section {
                        MailboxNote(text: store.settlingReason ?? "Whether Warmbly Cloud warms this mailbox changed since these settings opened, so saving waits. Close and open them again.", tone: .amber, symbol: "hourglass")
                    }
                }
                if cloud {
                    Section {
                        MailboxNote(text: "Saving sends these values to Warmbly Cloud, which keeps them. Cloud can't take 0 for a value that isn't 0 already.", symbol: "cloud")
                        if store.cloudLink?.reachable == false {
                            MailboxNote(text: "Warmbly Cloud can't be reached right now, so a save is likely to be refused.", tone: .amber, symbol: "wifi.exclamationmark")
                        }
                    }
                } else {
                    volumeSection
                }
                rampSection
                replySection
                windowSection
                daysSection
                if !issues.isEmpty {
                    Section {
                        ForEach(issues, id: \.self) { issue in
                            Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(WTheme.negative)
                        }
                    }
                }
            }
            .navigationTitle("Warmup settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(draftBody(for: seed) == nil || !issues.isEmpty || action.busy || !ownerSettled || store.warmupOwner != owner)
                }
            }
            .interactiveDismissDisabled(hasChanges)
        }
        .workspaceAction(action)
        .storeWorkspaceBound()
        .onAppear { if seed == nil { reseed() } }
    }

    // MARK: Sections

    private var volumeSection: some View {
        Section {
            Picker("Volume", selection: $mode) {
                Text("Automatic").tag("auto")
                Text("Manual").tag("manual")
            }
            .pickerStyle(.segmented)
        } footer: {
            Text(mode == "auto"
                ? "Recommended. Warmbly runs the recommended ramp and, while a campaign uses this mailbox, gives the campaign the send slots it needs.\((seed?.mode ?? "auto") == "auto" ? "" : " Saving switches to the recommended ramp.")"
                : "Your starting volume, daily increase and maximum apply exactly, campaign or not.")
        }
    }

    private var rampSection: some View {
        Section {
            number("Starting volume", value: $base, seeded: seed?.base, suffix: "a day")
            number("Daily increase", value: $increase, seeded: seed?.increase, suffix: "more a day")
            number("Maximum volume", value: $max, seeded: seed?.max, suffix: "a day")
        } header: {
            Text("Ramp")
        } footer: {
            Text(rampLocked ? "Warmbly sets these while Volume is Automatic. Choose Manual to change them." : "Keep the maximum conservative for a new mailbox, about 40 a day.")
        }
        .disabled(rampLocked)
    }

    private var replySection: some View {
        Section {
            number("Reply rate", value: $reply, seeded: seed?.replyRate, suffix: "%")
        } footer: {
            Text("The share of this mailbox's warmup sends each UTC day that are replies, when there's mail to reply to. Anything below 50% aims at 50%, because providers junk a reply less often than a new thread. 0% turns replies off.\(reply > 0 && reply < 50 ? " This one aims at 50%." : "")")
        }
    }

    private var windowSection: some View {
        Section {
            DatePicker("Start", selection: clock($start), displayedComponents: .hourAndMinute)
                .environment(\.timeZone, MailboxWarmupSchedule.utc)
                .frame(minHeight: 44)
            DatePicker("End", selection: clock($end), displayedComponents: .hourAndMinute)
                .environment(\.timeZone, MailboxWarmupSchedule.utc)
                .frame(minHeight: 44)
        } header: {
            Text("Window")
        } footer: {
            let zone = (account.timezone ?? "").isEmpty ? "the workspace timezone" : account.timezone ?? ""
            Text("Read in \(zone), on the same day: the end has to be later than the start.\(behaviorNote)")
        }
    }

    private var behaviorNote: String {
        guard !cloud, let behavior = store.behavior, behavior.enabled else { return "" }
        return " The sending plan is on, so warmup uses the overlap with its workday (starting \(MailboxClock.text(behavior.workStartMin))-\(MailboxClock.text(behavior.workStartMax)), ending \(MailboxClock.text(behavior.workEndMin))-\(MailboxClock.text(behavior.workEndMax))) and its break."
    }

    private var daysSection: some View {
        Section {
            Picker("Days", selection: $daysChoice) {
                if !cloud { Text("Follow sending plan").tag(DaysChoice.follow) }
                Text("Every day").tag(DaysChoice.every)
                Text("Choose days").tag(DaysChoice.custom)
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if daysChoice == .custom {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 8)], spacing: 8) {
                    ForEach(MailboxWarmupSchedule.days, id: \.bit) { day in
                        dayButton(day.short, name: day.name, bit: day.bit)
                    }
                }
                .padding(.vertical, 4)
                Button("Monday to Friday") { mask = MailboxWarmupSchedule.weekdays }
                    .frame(minHeight: 44)
            }
        } header: {
            Text("Days")
        } footer: {
            Text(daysFooter)
        }
    }

    private var daysFooter: String {
        switch daysChoice {
        case .follow:
            guard let behavior = store.behavior else { return "Uses the sending plan's days, or every day on a fixed schedule." }
            return behavior.enabled ? "Following the sending plan: \(MailboxWarmupSchedule.label(behavior.weekdays))." : "The sending plan is off, so this means every day."
        case .every:
            return "Warmup runs all seven days, including the weekend. Campaign days stay separate."
        case .custom:
            return "Warmup runs on \(MailboxWarmupSchedule.label(mask)). These days apply to warmup only; sending-plan hours and breaks still apply while the plan is on."
        }
    }

    private func dayButton(_ short: String, name: String, bit: Int) -> some View {
        let on = mask & (1 << bit) != 0
        return Button {
            mask ^= 1 << bit
        } label: {
            Text(short)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(on ? WTheme.inkInverse : WTheme.ink)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(on ? WTheme.ink : WTheme.raised, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(on ? Color.clear : WTheme.hairlineStrong, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func number(_ title: String, value: Binding<Int>, seeded: Int?, suffix: String) -> some View {
        let floor = cloud && (seeded ?? 0) != 0 ? 1 : 0
        let ceiling = Swift.max(100, seeded ?? 0)
        return Stepper(value: value, in: floor...ceiling) {
            LabeledContent(title, value: "\(value.wrappedValue) \(suffix)")
                .monospacedDigit()
        }
        .frame(minHeight: 44)
    }

    private func clock(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(
            get: { MailboxWarmupSchedule.date(minutes.wrappedValue) },
            set: { minutes.wrappedValue = MailboxWarmupSchedule.minutes(of: $0) }
        )
    }

    // MARK: Draft

    private var effectiveDays: Int {
        switch daysChoice {
        case .follow: 0
        case .every: MailboxWarmupSchedule.everyDay
        case .custom: mask & MailboxWarmupSchedule.everyDay
        }
    }

    private var issues: [String] {
        var out: [String] = []
        guard let seed else { return out }
        for (name, value, was) in [("Starting volume", base, seed.base), ("Daily increase", increase, seed.increase),
                                   ("Maximum volume", max, seed.max), ("Reply rate", reply, seed.replyRate)]
        where value != was {
            if value > 100 { out.append("\(name) can be at most 100.") }
            if cloud, value == 0 { out.append("\(name) can't be 0 while Warmbly Cloud warms this mailbox.") }
        }
        if !rampLocked, base != seed.base || max != seed.max, base > max {
            out.append("The starting volume can't be above the maximum.")
        }
        if end <= start { out.append("The window has to end later than it starts on the same day.") }
        if daysChoice == .custom, effectiveDays == 0 { out.append("Choose at least one day.") }
        return out
    }

    private var hasChanges: Bool { draftBody(for: seed) != nil }

    /// Only what the member changed; base and maximum travel together, as do the two ends of the window.
    private func draftBody(for seed: MailboxWarmupSnapshot?) -> MailboxUpdateBody? {
        guard let seed else { return nil }
        var body = MailboxUpdateBody()
        var changed = false
        if !cloud, mode != seed.mode {
            body.warmupVolumeMode = mode
            changed = true
        }
        if !rampLocked {
            if base != seed.base || max != seed.max {
                body.warmupBase = base
                body.warmupMax = max
                changed = true
            }
            if increase != seed.increase {
                body.warmupIncrease = increase
                changed = true
            }
        }
        if reply != seed.replyRate {
            body.warmupReplyRate = reply
            changed = true
        }
        if start != seed.start || end != seed.end {
            body.warmupStartTime = MailboxWarmupSchedule.text(start)
            body.warmupEndTime = MailboxWarmupSchedule.text(end)
            changed = true
        }
        let seededDays = cloud && seed.days == 0 ? MailboxWarmupSchedule.everyDay : seed.days
        if effectiveDays != seededDays {
            body.warmupDays = effectiveDays
            changed = true
        }
        return changed ? body : nil
    }

    private func reseed() {
        let snapshot = MailboxWarmupSnapshot(account)
        owner = store.warmupOwner
        seed = snapshot
        mode = snapshot.mode
        base = snapshot.base
        increase = snapshot.increase
        max = snapshot.max
        reply = snapshot.replyRate
        start = snapshot.start ?? MailboxWarmupSchedule.defaultStart
        end = snapshot.end ?? MailboxWarmupSchedule.defaultEnd
        let days = cloud && snapshot.days == 0 ? MailboxWarmupSchedule.everyDay : snapshot.days
        mask = days == 0 ? MailboxWarmupSchedule.everyDay : days
        daysChoice = days == 0 ? .follow : days == MailboxWarmupSchedule.everyDay ? .every : .custom
    }

    private func save() {
        guard let seed, let patch = draftBody(for: seed), issues.isEmpty, ownerSettled else { return }
        let expected = owner
        action.run({
            do {
                try await store.saveWarmupSettings(env.api, patch, reviewed: seed, owner: expected)
            } catch let issue as WorkspaceIssue {
                // A refused save shows what is stored now, so the next one is reviewed against it.
                reseed()
                throw issue
            }
            dismiss()
        }, in: env.session.currentOrgID)
    }
}

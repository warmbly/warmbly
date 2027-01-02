import SwiftUI

/// Guided creation (leads, emails, schedule, senders, review) that saves one draft and never sends, tests or starts.
struct CampaignGuidedSetup: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var draft: CampaignCreateDraft
    let submitter: CampaignCreateSubmitter
    let folders: [UserGroup]
    /// Asks the flow to save; it decides between a new request and a resend.
    let save: () -> Void
    /// Opens the saved draft after a partial save.
    let openSaved: () -> Void

    @State private var page = CampaignGuidedPage.leads
    @State private var forward = true
    @State private var stepIssue: String?
    @State private var removing: CampaignDraftEmail?

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var locked: Bool { submitter.busy || submitter.saved != nil }

    var body: some View {
        ZStack {
            Form { content }
                .id(page)
                .transition(.asymmetric(
                    insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                    removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)
                ))
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.88), value: page)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .top, spacing: 0) { progress }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .navigationTitle(page.title)
        .navigationBarTitleDisplayMode(.inline)
        // Leaving mid-save is safe (the flow keeps the answer), but the button would read as cancelling it.
        .navigationBarBackButtonHidden(submitter.busy)
        .sensoryFeedback(.impact(weight: .light), trigger: page)
        .onChange(of: draft.tagIDs) { _, _ in draft.sendersCleared = false }
        .confirmationDialog("Remove this follow-up?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { email in
            Button("Remove follow-up", role: .destructive) {
                draft.emails.removeAll { $0.id == email.id }
                removing = nil
            }
            Button("Keep it", role: .cancel) {}
        } message: { _ in
            Text("What you wrote in it is discarded.")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch page {
        case .leads: leadsPage
        case .emails: emailsPage
        case .schedule: schedulePage
        case .senders: sendersPage
        case .review: reviewPage
        }
    }

    // MARK: Chrome

    private var progress: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(CampaignGuidedPage.allCases) { target in
                    let current = target == page
                    Button { go(to: target) } label: {
                        Label(target.title, systemImage: target.symbol)
                            .font(.system(size: 13, weight: current ? .semibold : .regular))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .foregroundStyle(current ? Color.white : Color.primary)
                            .background(current ? AnyShapeStyle(WTheme.accent) : AnyShapeStyle(Color(.secondarySystemBackground)),
                                        in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(current ? .isSelected : [])
                    .accessibilityHint(target.rawValue > page.rawValue ? "Opens once the steps before it are complete." : "")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if let message = stepIssue ?? submitter.issue ?? submitter.savedNote
                ?? (access.create || submitter.saved != nil ? nil : "Your access doesn't allow creating campaigns in this workspace.") {
                Label(message, systemImage: submitter.uncertain && stepIssue == nil ? "questionmark.circle" : "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(submitter.uncertain && stepIssue == nil ? WTheme.warning : WTheme.negative)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if submitter.saved != nil {
                HStack(spacing: 10) {
                    if submitter.linkRetryable {
                        Button("Try linking again") { Task { await submitter.retryLink(env: env) } }
                            .buttonStyle(.bordered)
                            .disabled(submitter.busy)
                    }
                    Button("Open campaign", action: openSaved)
                        .buttonStyle(.borderedProminent)
                        .disabled(submitter.busy)
                }
                .frame(maxWidth: .infinity, minHeight: 50)
            } else {
                HStack(spacing: 10) {
                    if page != .leads {
                        Button("Back") { go(to: CampaignGuidedPage(rawValue: page.rawValue - 1) ?? .leads) }
                            .buttonStyle(.bordered)
                            .frame(minHeight: 50)
                            .disabled(submitter.busy)
                    }
                    if page == .review {
                        Button {
                            stepIssue = nil
                            if let first = draft.firstIssue() {
                                stepIssue = first.issue
                                go(to: first.page, force: true)
                            } else {
                                save()
                            }
                        } label: {
                            Group {
                                if submitter.busy { ProgressView() } else { Text(submitter.canResend(env.session) ? "Try saving again" : "Save draft") }
                            }
                            .frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(submitter.busy || !access.create)
                    } else {
                        Button { go(to: CampaignGuidedPage(rawValue: page.rawValue + 1) ?? .review) } label: {
                            Text("Next").frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                if page != .review {
                    Button("Skip to review") { go(to: .review) }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(.bar)
        .animation(.easeOut(duration: 0.2), value: stepIssue)
    }

    /// Back is always open; forward only past pages that are complete, and the reason shows when it isn't.
    private func go(to target: CampaignGuidedPage, force: Bool = false) {
        guard target != page else { return }
        if !force, target.rawValue > page.rawValue {
            for skipped in CampaignGuidedPage.allCases where skipped.rawValue >= page.rawValue && skipped.rawValue < target.rawValue {
                if let issue = issue(on: skipped) {
                    stepIssue = issue
                    if skipped != page { withAnimation { page = skipped } }
                    return
                }
            }
        }
        stepIssue = nil
        submitter.dismissIssue()
        forward = target.rawValue > page.rawValue
        page = target
    }

    private func issue(on page: CampaignGuidedPage) -> String? {
        switch page {
        case .leads: draft.leadsIssue
        case .emails: draft.emailsIssue
        case .schedule: draft.scheduleIssue()
        case .senders: draft.sendersIssue ?? draft.allocation.issue
        case .review: draft.nameIssue(required: false)
        }
    }

    // MARK: Leads

    @ViewBuilder
    private var leadsPage: some View {
        Section {
            if access.pickSegments {
                WorkspaceSelection(title: "Lists", source: .segments, multiple: true, selected: $draft.segmentIDs)
                    .disabled(locked)
                if !draft.segmentIDs.isEmpty {
                    Button("Clear lists", role: .destructive) { draft.segmentIDs = [] }
                        .disabled(locked)
                }
            } else {
                Label("Choosing lists needs access to contacts. You can add leads from the campaign after saving.",
                      systemImage: "lock")
                    .foregroundStyle(WTheme.inkSecondary)
            }
        } header: {
            Text("Who to email")
        } footer: {
            Text("Optional. After the draft is saved, members of each linked list become leads and stay in sync while it's linked. Leads can also be added on the campaign later.")
        }
        if let issue = draft.leadsIssue {
            Section { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
        }
    }

    // MARK: Emails

    @ViewBuilder
    private var emailsPage: some View {
        ForEach(Array(draft.emails.enumerated()), id: \.element.id) { index, email in
            Section {
                NavigationLink {
                    CampaignDraftEmailEditor(email: emailBinding(email.id), index: index)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(email.subject.isEmpty ? (index == 0 ? "No subject yet" : "Reply in the same thread") : email.subject)
                            .font(.body.weight(.medium))
                            .foregroundStyle(email.subject.isEmpty ? WTheme.inkSecondary : Color.primary)
                            .lineLimit(1)
                        Text(email.hasBody ? email.plain.trimmedField : "No body yet")
                            .font(.footnote)
                            .foregroundStyle(WTheme.inkSecondary)
                            .lineLimit(2)
                    }
                    .padding(.vertical, 2)
                }
                .disabled(locked)
                if index > 0 {
                    PreciseIntegerField(
                        title: "Wait before sending", state: .whole(email.wait), range: CampaignCreateDraft.waitDays,
                        unit: "days", format: { $0 == 1 ? "1 day" : "\($0) days" }, steps: [1, 7],
                        shortcuts: [.init(label: "2 days", value: 2), .init(label: "3 days", value: 3), .init(label: "1 week", value: 7)],
                        note: "Days after the previous email.", disabled: locked
                    ) { value in
                        if let value, let i = draft.emails.firstIndex(where: { $0.id == email.id }) { draft.emails[i].wait = value }
                    }
                    Button("Remove follow-up", role: .destructive) {
                        if email.hasContent { removing = email } else { draft.emails.removeAll { $0.id == email.id } }
                    }
                    .disabled(locked)
                }
                if let issue = draft.emailIssue(email, index: index) {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative).font(.footnote)
                }
            } header: {
                Text(index == 0 ? "First email" : "Follow-up \(index)")
            } footer: {
                if index > 0, email.hasContent {
                    Text(email.subject.isEmpty ? "No subject: it replies in the conversation the earlier email started."
                         : "A subject different from the conversation's starts a new thread.")
                }
            }
        }
        Section {
            Button("Add a follow-up", systemImage: "plus") {
                draft.emails.append(CampaignDraftEmail(wait: 3))
            }
            .disabled(locked || draft.emails.count >= CampaignCreateDraft.emailsMax)
        } footer: {
            Text("Optional. Emails can be left for later; blank follow-ups are left out. Branches, actions and A/B tests are added on the campaign after saving.")
        }
        if let issue = draft.emailsIssue {
            Section { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
        }
    }

    private func emailBinding(_ id: UUID) -> Binding<CampaignDraftEmail> {
        Binding(get: { draft.emails.first { $0.id == id } ?? CampaignDraftEmail(wait: 0) },
                set: { value in if let i = draft.emails.firstIndex(where: { $0.id == id }) { draft.emails[i].copy = value.copy } })
    }

    // MARK: Schedule

    @ViewBuilder
    private var schedulePage: some View {
        Section {
            HStack(spacing: 6) {
                ForEach(0..<7, id: \.self) { day in dayButton(day) }
            }
            .padding(.vertical, 4)
            HStack {
                Button("Weekdays") { draft.days = CampaignCreateDraft.weekdays }
                Spacer()
                Button("Every day") { draft.days = CampaignCreateDraft.everyDay }
            }
            .buttonStyle(.borderless)
            .frame(minHeight: 44)
            DatePicker("Starts at", selection: clock(\.startMinutes), displayedComponents: .hourAndMinute)
            DatePicker("Ends at", selection: clock(\.endMinutes), displayedComponents: .hourAndMinute)
        } header: {
            Text("Sending window")
        } footer: {
            Text("\(draft.daysLabel), \(CampaignCreateDraft.clock(draft.startMinutes))–\(CampaignCreateDraft.clock(draft.endMinutes)). Different hours for each day can be set on the campaign's Schedule after saving.")
        }
        .environment(\.timeZone, .gmt)
        .disabled(locked)

        Section {
            Toggle("Use the workspace's time zone", isOn: Binding(
                get: { draft.timezone.isEmpty },
                set: { draft.timezone = $0 ? "" : TimeZone.current.identifier }
            ))
            if !draft.timezone.isEmpty {
                NavigationLink {
                    CampaignTimeZoneList(selection: $draft.timezone)
                } label: {
                    LabeledContent("Time zone", value: draft.timezone)
                }
            }
            Toggle("Send in each lead's time zone", isOn: $draft.recipientTime)
        } header: {
            Text("Time zone")
        } footer: {
            Text(draft.recipientTime
                 ? "The window lands in each lead's own day, worked out from their country, state, city or time zone. Leads with no location use the zone above."
                 : "The window is read in this zone. Following the workspace keeps it in step if the workspace's zone changes.")
        }
        .disabled(locked)

        Section {
            Picker("Start", selection: $draft.startLater) {
                Text("When I start it").tag(false)
                Text("Not before a time").tag(true)
            }
            if draft.startLater {
                DatePicker("Not before", selection: $draft.startAt, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
            }
        } header: {
            Text("Start")
        } footer: {
            Text("Saving never starts the campaign. Once you start it, sending waits until this time (your device's clock).")
        }
        .disabled(locked)

        Section {
            PreciseIntegerField(
                title: "Maximum per mailbox per day", state: .whole(draft.dailyLimit), range: CampaignEstimateRequest.dailyLimits,
                unit: "a day", steps: [1, 10],
                shortcuts: [.init(label: "10", value: 10), .init(label: "25", value: 25), .init(label: "50", value: 50)],
                note: "A ceiling, not a daily target. Ramp-up, mailbox health and shared capacity can lower it.", disabled: locked
            ) { value in if let value { draft.dailyLimit = value } }
            if draft.dailyLimit > 100 {
                Label("Above 100 a day per mailbox is a lot for cold mail. Only go there with a proven reputation.",
                      systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(WTheme.warning)
            }
            Picker("Volume grows", selection: $draft.ramp) {
                ForEach(CampaignRampMode.allCases) { Text($0.label).tag($0) }
            }
            .disabled(locked)
            if draft.ramp == .schedule {
                PreciseIntegerField(title: "Start at", state: .whole(draft.rampStart), range: 1...5000, unit: "a day",
                                    check: { $0 > draft.rampCeiling ? "Start can't be above the ceiling." : nil },
                                    disabled: locked) { value in if let value { draft.rampStart = value } }
                PreciseIntegerField(title: "Add each day", state: .whole(draft.rampIncrement), range: 0...100, unit: "a day",
                                    disabled: locked) { value in if let value { draft.rampIncrement = value } }
                PreciseIntegerField(title: "Ceiling", state: .whole(draft.rampCeiling), range: 1...5000, unit: "a day",
                                    check: { $0 < draft.rampStart ? "The ceiling can't be below the start." : nil },
                                    disabled: locked) { value in if let value { draft.rampCeiling = value } }
            }
        } header: {
            Text("Pace")
        } footer: {
            Text(rampNote)
        }

        Section("Rules") {
            Toggle("Stop on reply", isOn: $draft.stopOnReply)
            Toggle("Stop when a meeting is booked", isOn: $draft.stopOnMeeting)
            Toggle("Open tracking", isOn: $draft.openTracking)
            Toggle("Link tracking", isOn: $draft.linkTracking)
            Toggle("UTM tags on links", isOn: $draft.utmTracking)
            Toggle("Unsubscribe header", isOn: $draft.unsubscribeHeader)
        }
        .disabled(locked)

        if let issue = draft.scheduleIssue() {
            Section { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
        }
    }

    private var rampNote: String {
        switch draft.ramp {
        case .replies: "Mailboxes leaving warmup earn more volume as leads reply, up to the maximum."
        case .schedule: "Each mailbox starts low and adds the same amount every day until the ceiling or the maximum."
        case .full: "Every mailbox may send up to the maximum from the first day."
        }
    }

    private func dayButton(_ day: Int) -> some View {
        let on = draft.days & (1 << day) != 0
        let name = CampaignCreateDraft.dayNames[day]
        return Button {
            draft.days ^= 1 << day
        } label: {
            Text(String(name.prefix(1)))
                .font(.system(size: 14, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 40)
                .foregroundStyle(on ? Color.white : Color.primary)
                .background(on ? AnyShapeStyle(WTheme.accent) : AnyShapeStyle(Color(.tertiarySystemFill)), in: Circle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(name)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Minutes past midnight as a wall-clock time, read in GMT so no zone or DST shifts it.
    private func clock(_ key: WritableKeyPath<CampaignCreateDraft, Int>) -> Binding<Date> {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let midnight = calendar.startOfDay(for: .now)
        return Binding(
            get: { midnight.addingTimeInterval(TimeInterval(draft[keyPath: key] * 60)) },
            set: { date in
                let parts = calendar.dateComponents([.hour, .minute], from: date)
                draft[keyPath: key] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            }
        )
    }

    // MARK: Senders

    @ViewBuilder
    private var sendersPage: some View {
        Section {
            WorkspaceSelection(title: "Mailbox tags", source: .tags, multiple: true, selected: $draft.tagIDs)
                .disabled(locked)
            if !draft.tagIDs.isEmpty {
                Button("Use all active mailboxes", role: .destructive) { draft.tagIDs = [] }
                    .disabled(locked)
            }
        } header: {
            Text("Who sends")
        } footer: {
            Text(draft.tagIDs.isEmpty
                 ? "No tags chosen: every active mailbox in the workspace may send for this campaign. Pick tags to narrow it, or choose mailboxes one by one on the campaign after saving."
                 : "Active mailboxes with any of these tags send for this campaign.")
        }
        if let issue = draft.sendersIssue {
            Section {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                Button("Use every active mailbox") {
                    draft.sendersCleared = false
                    stepIssue = nil
                }
                .disabled(locked)
            }
        }
        SenderAllocationFields(value: $draft.allocation, disabled: locked)
        Section("Shared senders") {
            CampaignProjectionPreview(draft: draft.estimateDocument())
            Text("Timing assumes active campaigns keep sharing these mailboxes. The launch check shows today's impact.")
                .font(.footnote)
                .foregroundStyle(WTheme.inkSecondary)
        }
    }

    // MARK: Review

    @ViewBuilder
    private var reviewPage: some View {
        if submitter.saved != nil {
            Section {
                Label(submitter.savedHere(env.session).map { "\($0.name) was saved as a draft." } ?? "Saved as a draft in the workspace you started in.",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(WTheme.positive)
                if let linkIssue = submitter.linkIssue {
                    Text(linkIssue).font(.footnote).foregroundStyle(WTheme.warning)
                }
            }
        }
        Section {
            TextField(CampaignCreateDraft.generatedName(), text: $draft.name)
                .submitLabel(.done)
            TextField("Description (optional)", text: $draft.description, axis: .vertical)
                .lineLimit(1...4)
            if folders.isEmpty == false {
                Picker("Folder", selection: $draft.folderID) {
                    Text("None").tag(String?.none)
                    ForEach(folders) { folder in Text(folder.name ?? "Folder").tag(Optional(folder.id)) }
                }
            }
        } header: {
            Text("Name")
        } footer: {
            if let issue = draft.nameIssue(required: false) {
                Text(issue).foregroundStyle(WTheme.negative)
            } else if draft.trimmedName.isEmpty {
                Text("Left blank, it's saved as “\(CampaignCreateDraft.generatedName())”. You can rename it later.")
            }
        }
        .disabled(locked)

        Section("Summary") {
            summaryRow("Leads", draft.segmentIDs.isEmpty ? "None yet, add them later" : listsLabel, page: .leads)
            summaryRow("Emails", emailsLabel, page: .emails)
            summaryRow("Schedule", "\(draft.daysLabel), \(CampaignCreateDraft.clock(draft.startMinutes))–\(CampaignCreateDraft.clock(draft.endMinutes))", page: .schedule)
            summaryRow("Time zone", (draft.timezone.isEmpty ? "Workspace's" : draft.timezone) + (draft.recipientTime ? ", each lead's own day" : ""), page: .schedule)
            summaryRow("Start", draft.startLater ? "Not before \(draft.startAt.formatted(date: .abbreviated, time: .shortened))" : "When you start it", page: .schedule)
            summaryRow("Pace", "Up to \(draft.dailyLimit) per mailbox a day · \(draft.rampLabel)", page: .schedule)
            summaryRow("Senders", draft.tagIDs.isEmpty ? "All active mailboxes" : "Mailboxes tagged with \(draft.tagIDs.count == 1 ? "1 tag" : "\(draft.tagIDs.count) tags")", page: .senders)
            summaryRow("Shared senders", "\(draft.allocation.label) · Due follow-ups first", page: .senders)
            summaryRow("Rules", draft.rulesLabel, page: .schedule)
        }

        Section {
            CampaignProjectionPreview(draft: draft.estimateDocument())
        } header: {
            Text("Estimate")
        } footer: {
            Text("A projection from the answers above, not a promise of delivery.")
        }

        Section("When you save") {
            Label("Saves a draft. Nothing is sent, tested or started.", systemImage: "tray.and.arrow.down")
            if !draft.segmentIDs.isEmpty {
                Label("Then links \(listsLabel): their members become leads of this draft right away and keep syncing while they're linked.",
                      systemImage: "link")
            }
            Label("Starting happens later from the campaign, after its launch review.", systemImage: "play.circle")
        }
        .font(.subheadline)
    }

    private var listsLabel: String {
        draft.segmentIDs.count == 1 ? "1 list" : "\(draft.segmentIDs.count) lists"
    }

    private var emailsLabel: String {
        let count = draft.written.count
        if count == 0 { return "None yet, write them later" }
        return count == 1 ? "1 email" : "1 email and \(count - 1) follow-up\(count == 2 ? "" : "s")"
    }

    private func summaryRow(_ title: String, _ value: String, page target: CampaignGuidedPage) -> some View {
        Button { go(to: target, force: true) } label: {
            LabeledContent(title) {
                Text(value).multilineTextAlignment(.trailing)
            }
        }
        .tint(.primary)
        .disabled(locked)
        .accessibilityHint("Edit \(target.title.lowercased())")
    }
}

/// One email of the new campaign in the shared rich editor; plain text, HTML and code all stay as written.
struct CampaignDraftEmailEditor: View {
    @Binding var email: CampaignDraftEmail
    let index: Int

    var body: some View {
        Form {
            CampaignCopyFields(data: $email.copy, campaignID: nil, stepID: nil, supportsCode: true, subjectNeeded: index == 0)
            if index > 0 {
                Section {
                } footer: {
                    Text("Leave the subject blank to reply in the conversation the earlier email started. A different subject starts a new thread.")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(index == 0 ? "First email" : "Follow-up \(index)")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Every zone the device knows, searchable; the server checks the name again when saving.
struct CampaignTimeZoneList: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String
    @State private var search = ""

    private var zones: [String] {
        let all = TimeZone.knownTimeZoneIdentifiers.sorted()
        let query = search.trimmedField
        guard !query.isEmpty else { return all }
        return all.filter { $0.replacingOccurrences(of: "_", with: " ").localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List(zones, id: \.self) { zone in
            Button {
                selection = zone
                dismiss()
            } label: {
                HStack {
                    Text(zone.replacingOccurrences(of: "_", with: " "))
                    Spacer()
                    if zone == selection { Image(systemName: "checkmark").foregroundStyle(WTheme.accent) }
                }
            }
            .tint(.primary)
            .accessibilityAddTraits(zone == selection ? .isSelected : [])
        }
        .searchable(text: $search, prompt: "Search time zones")
        .navigationTitle("Time zone")
        .navigationBarTitleDisplayMode(.inline)
    }
}

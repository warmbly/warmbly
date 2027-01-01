import SwiftUI

/// One sending-rules section, edited with real controls and the server's own bounds.
struct OutreachSectionForm: View {
    let section: OutreachRules.Section
    @Binding var data: WorkspaceDocument
    let campaign: Bool
    let saved: [WorkspaceDocument]

    private var doc: Binding<WorkspaceDocument> { $data.object(section.id) }
    private var issues: [OutreachRules.Issue] {
        OutreachRules.issues(data, campaign: campaign, saved: saved).filter { $0.section == section.id }
    }

    var body: some View {
        Form {
            Section { Text(section.detail).font(.subheadline).foregroundStyle(.secondary) }
            if !issues.isEmpty {
                Section("Fix before saving") {
                    ForEach(issues) { Label($0.message, systemImage: "exclamationmark.circle").foregroundStyle(WTheme.negative) }
                }
            }
            content
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(section.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var content: some View {
        switch section.id {
        case "send_time_optimization": sendingHours
        case "ab_testing": abTesting
        case "bounce_pipeline": bounces
        case "unsubscribe": OutreachOptOut(doc: doc)
        case "reply_intent": replies
        case "inbox_tagging": tagging
        case "external_warmup": externalWarmup
        case "preflight": preflight
        case "task_reliability": taskRetries
        default: dashboard
        }
    }

    private func toggle(_ key: String, _ detail: String? = nil, default fallback: Bool = false) -> some View {
        OutreachToggle(title: OutreachRules.fieldName(section.id, key), detail: detail, isOn: doc.flag(key, default: fallback))
    }

    // MARK: Sending hours

    @ViewBuilder private var sendingHours: some View {
        Section {
            toggle("enabled", "It obeys the campaign schedule and each mailbox's working hours as well. Off by default.")
        }
        Section {
            toggle("use_contact_timezone", "Uses the contact's timezone, state, city, country or location, then their phone number and email domain.", default: true)
            NavigationLink {
                OutreachTimeZonePicker(selection: doc.string("default_contact_timezone", default: "UTC"))
            } label: {
                LabeledContent("Fallback timezone", value: doc.wrappedValue.text("default_contact_timezone", "UTC"))
                    .frame(minHeight: 44)
            }
            OutreachToggle(title: "Skip weekends", detail: "Push a send that would land on Saturday or Sunday to the next weekday.",
                           isOn: Binding(get: { OutreachRules.skipsWeekends(doc.wrappedValue) }, set: { skip in
                               let current = OutreachRules.number(doc.wrappedValue, "weekend_weight_multiplier") ?? 0.5
                               if skip == (current < 1) { return }
                               doc.wrappedValue["weekend_weight_multiplier"] = .number(skip ? Decimal(string: "0.5")! : 1)
                           }))
        } footer: {
            Text("The fallback is used when a contact's timezone can't be worked out.")
        }
        Section {
            OutreachHourGrid(hours: Binding(get: { OutreachRules.hours(doc.wrappedValue) }, set: { hours in
                doc.wrappedValue["preferred_hours"] = .array(hours.sorted().map(WorkspaceValue.integer))
            }))
        } header: {
            Text("Delivery hours")
        } footer: {
            Text("Sends wait for: \(OutreachRules.describeHours(OutreachRules.hours(doc.wrappedValue))), in the recipient's day.")
        }
    }

    // MARK: A/B testing

    @ViewBuilder private var abTesting: some View {
        Section {
            toggle("enabled", "Off, steps send their first variant and no winner is judged.")
            let rule = doc.wrappedValue.text("default_winning_rule", "reply_rate")
            Picker("Winner by", selection: doc.string("default_winning_rule", default: "reply_rate")) {
                if !OutreachRules.winnerRules.contains(where: { $0.0 == rule }) {
                    Text(OutreachRules.winnerName(rule)).tag(rule)
                }
                ForEach(OutreachRules.winnerRules, id: \.0) { Text($0.1).tag($0.0) }
            }
            .frame(minHeight: 44)
            OutreachCount(title: "Minimum contacts per arm", unit: "contacts", range: 1...Int.max, fallback: 30, value: doc.wrappedValue["min_sample_size"]) {
                doc.wrappedValue["min_sample_size"] = $0
            }
            toggle("auto_promote_winner", "Once a step's winner is significant, every new contact at that step gets it and the other arms are paused. You can resume any arm afterwards.")
        } footer: {
            Text("A winner is named once every arm has at least the minimum delivered contacts and the leader is ahead at 95% confidence.")
        }
    }

    // MARK: Bounces

    @ViewBuilder private var bounces: some View {
        Section {
            toggle("enabled")
            toggle("auto_suppress_on_bounce", "Only a bounce that clearly says the address can't receive mail suppresses it. A full mailbox or a temporary failure does not.")
            toggle("auto_suppress_on_complaint", "A spam complaint puts the address on the suppression list.")
            toggle("auto_suppress_on_unsubscribe", "An unsubscribe puts the address on the suppression list.")
        } footer: {
            Text("No campaign emails an address on the suppression list. Removing an entry is done from the list itself.")
        }
        Section {
            toggle("auto_pause_campaign_on_spike", "Pause a campaign whose bounce or complaint rate climbs past these lines.")
            OutreachPercent(title: OutreachRules.fieldName(section.id, "pause_bounce_rate_threshold"), value: doc.wrappedValue["pause_bounce_rate_threshold"]) {
                doc.wrappedValue["pause_bounce_rate_threshold"] = $0
            }
            OutreachPercent(title: OutreachRules.fieldName(section.id, "pause_complaint_rate_threshold"), value: doc.wrappedValue["pause_complaint_rate_threshold"]) {
                doc.wrappedValue["pause_complaint_rate_threshold"] = $0
            }
        } footer: {
            Text("Percent of delivered mail, from 0 to 100. Zero turns that line off. A campaign is only judged once it has sent enough to tell.")
        }
    }

    // MARK: Replies

    @ViewBuilder private var replies: some View {
        Section {
            toggle("enabled", "Off, replies are not read for intent and none of the actions below run.")
        }
        Section("Keywords") {
            ForEach(["positive_keywords", "negative_keywords", "out_of_office_keywords", "question_keywords"], id: \.self) { key in
                WorkspaceStringList(title: OutreachRules.fieldName(section.id, key), values: doc.strings(key))
            }
        }
        Section {
            toggle("auto_create_crm_task", "One task per classified reply, assigned to the mailbox owner and due in 24 hours.")
            OutreachIntentChecks(reply: doc)
        } header: {
            Text("Tasks")
        }
        Section {
            toggle("auto_suppress_on_unsubscribe_keyword", "A reply saying unsubscribe, remove me or stop puts the sender on the suppression list at once.")
            toggle("auto_pause_on_negative", "A negative reply pauses the campaign it answered.")
            toggle("hold_on_out_of_office", "Holds the next step in every campaign until they are back. A readable return date is used first.")
            OutreachCount(title: "Hold when no return date", unit: "days", range: OutreachRules.awayHold, fallback: OutreachRules.awayHoldDefault,
                          value: doc.wrappedValue["out_of_office_hold_days"], steps: [1, 7]) { doc.wrappedValue["out_of_office_hold_days"] = $0 }
            toggle("stop_all_campaigns_on_reply", "A reply also holds the contact in every other campaign they are in, for a year. Each hold shows on that campaign's Leads tab.")
        } header: {
            Text("Actions")
        } footer: {
            Text("A reply from a person always stops the campaign they answered when that campaign stops on reply. Auto-replies never count as a reply.")
        }
    }

    // MARK: Inbox tagging

    @ViewBuilder private var tagging: some View {
        Section {
            toggle("hold_on_not_now", "A reply that is open in principle but wrong on timing parks the contact's sequences in every campaign.")
            OutreachCount(title: "Hold not now for", unit: "days", range: OutreachRules.notNowHold, fallback: OutreachRules.notNowHoldDefault,
                          value: doc.wrappedValue["not_now_hold_days"], steps: [1, 7]) { doc.wrappedValue["not_now_hold_days"] = $0 }
            toggle("stop_on_declined", "Not interested, or not the right person: sequences are parked for a year. Nothing is unsubscribed or deleted.")
            toggle("task_on_call_request", "A reply asking for a call or proposing a time opens a high-priority task for the mailbox owner.")
            toggle("suppress_on_removal_request", "Adds the sender to the suppression list when the classifier is strongly sure the reply asks to stop. Permanent until a member removes the entry.")
            toggle("action_required_in_inbox", "Automated mail that needs someone to act, such as a failed payment or a suspended account, stays in the inbox labelled Action required.")
        } footer: {
            Text("Holds and stops show on the campaign's Leads tab, where a member lifts them. A task is an ordinary CRM task.")
        }
        if !campaign {
            Section {
                NavigationLink {
                    OutreachLanguagePicker(codes: doc.strings("languages"))
                } label: {
                    let codes = doc.wrappedValue.strings("languages")
                    LabeledContent("Tagging languages", value: codes.isEmpty ? "Default set" : codes.map(OutreachRules.languageName).joined(separator: ", "))
                        .frame(minHeight: 44)
                }
            } footer: {
                Text("Languages only change how tagging reads a message; they never change a message's kind or intent on their own.")
            }
            OutreachQuestionList(questions: doc.rows("questions"), saved: saved)
        }
    }

    // MARK: External warmup

    @ViewBuilder private var externalWarmup: some View {
        Section {
            toggle("hide_warmbly_marked", "Hides mail carrying a Warmbly warmup marker this workspace did not send, such as the same mailbox warming in Warmbly Cloud. Outlook strips that marker, so add a tag for mail from there.")
        }
        OutreachWarmupTags(tags: doc.strings("tags"))
    }

    // MARK: Launch checks, retries, dashboard

    @ViewBuilder private var preflight: some View {
        Section {
            toggle("enabled")
            ForEach(["check_tracking_domain", "check_unsubscribe_header", "check_ab_variant_configured", "check_daily_limit", "check_schedule_window"], id: \.self) {
                toggle($0)
            }
        }
        Section {
            toggle("check_content_score", "Scores each step's copy for spam signals at launch and again per send. Advisory only; it never blocks or delays a send.")
            OutreachCount(title: "Minimum copy score", unit: "of 100", range: OutreachRules.contentScore, fallback: 60,
                          value: doc.wrappedValue["min_content_score"], steps: [1, 10]) { doc.wrappedValue["min_content_score"] = $0 }
        } footer: {
            Text("Copy scoring below this is flagged. Higher is stricter.")
        }
    }

    @ViewBuilder private var taskRetries: some View {
        Section {
            toggle("enabled")
            toggle("dlq_enabled", "A task that runs out of attempts is kept for review and replay instead of dropped.")
            OutreachCount(title: "Attempts per task", unit: "attempts", range: 1...Int.max, fallback: 5, value: doc.wrappedValue["max_attempts"], steps: [1, 5]) {
                doc.wrappedValue["max_attempts"] = $0
            }
            OutreachCount(title: "Execution window", unit: "seconds", range: 1...Int.max, fallback: 300,
                          value: doc.wrappedValue["execution_window_seconds"], steps: [1, 60, 3600], format: PreciseInteger.duration) {
                doc.wrappedValue["execution_window_seconds"] = $0
            }
        }
    }

    @ViewBuilder private var dashboard: some View {
        Section {
            toggle("enabled")
            toggle("show_suppression_log")
            toggle("show_intent_summary")
            toggle("show_dlq_stats")
        }
    }
}

// MARK: Controls

/// A switch with its consequence under it, the whole row touch-sized.
struct OutreachToggle: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .frame(minHeight: 44)
    }
}

/// A whole number with its unit, read and entered exactly; an out-of-range or unreadable value is shown and flagged, never clamped.
struct OutreachCount: View {
    let title: String
    let unit: String
    let range: ClosedRange<Int>
    let fallback: Int
    let value: WorkspaceValue?
    var steps: [Int] = [1, 10, 100]
    var format: ((Int) -> String)?
    let set: (WorkspaceValue?) -> Void

    var body: some View {
        PreciseIntegerField(title: title, state: PreciseIntegerState(value), range: range, unit: unit, format: format,
                            unsetLabel: "Default \(format?(fallback) ?? "\(fallback.formatted()) \(unit)")", steps: steps,
                            note: "Leave empty to use the default of \(fallback.formatted()) \(unit).", allowsUnset: true) {
            set($0.map(WorkspaceValue.integer))
        }
    }
}

/// A percentage of delivered mail, where zero means off.
struct OutreachPercent: View {
    let title: String
    let value: WorkspaceValue?
    let set: (WorkspaceValue?) -> Void

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField("0", value: Binding<Decimal?>(get: {
                    if case .number(let n) = value { return n }
                    return nil
                }, set: { set($0.map(WorkspaceValue.number)) }), format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 90)
                    .accessibilityLabel("\(title), percent")
                Text("%").foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 44)
    }
}

/// A one-line piece of copy with its limit counted as the server counts it.
struct OutreachLine: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    let limit: Int

    var body: some View {
        let count = OutreachRules.length(OutreachRules.oneLine(text))
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Text("\(count)/\(limit)").font(.caption.monospacedDigit())
                    .foregroundStyle(count > limit ? WTheme.negative : .secondary)
                    .accessibilityLabel("\(count) of \(limit) characters")
            }
            TextField(placeholder, text: $text, axis: .vertical).lineLimit(1...5)
        }
        .padding(.vertical, 4)
    }
}

/// Twenty-four hour slots, each a touch-sized button.
private struct OutreachHourGrid: View {
    @Binding var hours: [Int]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
            ForEach(0..<24, id: \.self) { h in
                let on = hours.contains(h)
                Button {
                    if on { hours.removeAll { $0 == h } } else { hours.append(h) }
                } label: {
                    Text(OutreachRules.hour(h))
                        .font(.subheadline.monospacedDigit())
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(on ? WTheme.accentDeep : WTheme.ink)
                        .background(on ? WTheme.accentSoft : WTheme.fill, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OutreachRules.hour(h))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(.vertical, 6)
    }
}

/// The intents that open a task; unset means the default human set, and the two machine intents move together.
private struct OutreachIntentChecks: View {
    @Binding var reply: WorkspaceDocument

    private var explicit: Bool { if case .array = reply["crm_task_intents"] { return true }; return false }

    var body: some View {
        let selected = OutreachRules.taskIntents(reply)
        ForEach(OutreachRules.taskIntentChoices, id: \.id) { choice in
            let ids = choice.id == "out_of_office" ? OutreachRules.automatedIntents : [choice.id]
            OutreachToggle(title: choice.label, detail: choice.detail, isOn: Binding(get: { ids.contains(where: selected.contains) }, set: { on in
                var next = OutreachRules.taskIntents(reply).filter { !ids.contains($0) }
                if on { next += ids }
                reply["crm_task_intents"] = .strings(next)
            }))
            .disabled(!reply.flag("auto_create_crm_task"))
        }
        if explicit {
            Button("Use the default: every human reply") { reply["crm_task_intents"] = nil }
                .frame(minHeight: 44)
        } else {
            Text("Using the default: every human reply, and no automated one.").font(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// The in-body opt-out, with a preview of exactly what is appended.
private struct OutreachOptOut: View {
    @Binding var doc: WorkspaceDocument

    private var mode: String { doc.text("mode", "text") }

    var body: some View {
        Section {
            Picker("Opt-out line", selection: $doc.string("mode", default: "text")) {
                if !["text", "link", "off"].contains(mode) { Text(mode.workspaceLabel).tag(mode) }
                Text("Reply to opt out").tag("text")
                Text("Unsubscribe link").tag("link")
                Text("Nothing").tag("off")
            }
            .pickerStyle(.inline)
        } footer: {
            switch mode {
            case "link": Text("A sentence with a real unsubscribe link: one click on a confirmation page. It reads as bulk mail where a reply reads as a person, and a plain-text campaign prints the full address.")
            case "off": Text("No opt-out in the body. Keep each campaign's unsubscribe header on, or recipients can only reply.")
            default: Text("A plain sentence inviting a reply. It reads like a personal email, and a reply asking to stop is honoured automatically.")
            }
        }
        if mode == "text" {
            Section {
                OutreachLine(title: "Wording", placeholder: OutreachRules.defaultOptOutText, text: $doc.string("text"), limit: OutreachRules.copyMaxLength)
            } footer: { Text("One sentence after the signature. Left blank, the default above is used.") }
        } else if mode == "link" {
            Section {
                OutreachLine(title: "Wording before the link", placeholder: OutreachRules.defaultLinkIntro, text: $doc.string("link_intro"), limit: OutreachRules.copyMaxLength)
                OutreachLine(title: "Link text", placeholder: OutreachRules.defaultLinkText, text: $doc.string("link_text"), limit: OutreachRules.copyMaxLength)
            } footer: { Text("Left blank, the defaults above are used.") }
        }
        Section("Preview") {
            Group {
                switch mode {
                case "off":
                    Text("Nothing is added after the signature.").foregroundStyle(.secondary)
                case "link":
                    Text("\(copy("link_intro", OutreachRules.defaultLinkIntro)) \(Text(copy("link_text", OutreachRules.defaultLinkText)).underline().foregroundStyle(WTheme.accentDeep))")
                default:
                    Text(copy("text", OutreachRules.defaultOptOutText))
                }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
    }

    /// The line as the server stores and sends it: whitespace collapsed, the default when blank.
    private func copy(_ key: String, _ fallback: String) -> String {
        let line = OutreachRules.oneLine(doc.text(key))
        return line.isEmpty ? fallback : line
    }
}

/// Tags another warmup service puts in its mail; each is checked before it joins the list.
private struct OutreachWarmupTags: View {
    @Binding var tags: [String]
    @State private var draft = ""

    private var problem: String? {
        let value = draft.trimmedField
        guard !value.isEmpty else { return nil }
        if let problem = OutreachRules.warmupTagProblem(value) { return problem.prefix(1).uppercased() + problem.dropFirst() }
        if tags.contains(where: { $0.lowercased() == value.lowercased() }) { return "That tag is already on the list (tags ignore case)." }
        if tags.count >= OutreachRules.warmupTagsMax { return "At most \(OutreachRules.warmupTagsMax) tags." }
        return nil
    }

    var body: some View {
        Section {
            ForEach(Array(tags.enumerated()), id: \.offset) { index, tag in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tag).textSelection(.enabled)
                        if let issue = OutreachRules.warmupTagProblem(tag) {
                            Text(issue.prefix(1).uppercased() + issue.dropFirst()).font(.footnote).foregroundStyle(WTheme.negative)
                        }
                    }
                    Spacer()
                    Button("Remove", systemImage: "minus.circle", role: .destructive) {
                        if tags.indices.contains(index) { tags.remove(at: index) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("Remove \(tag)")
                }
            }
            HStack {
                TextField("Paste a warmup tag", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(add)
                Button("Add", action: add)
                    .buttonStyle(.borderless)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(draft.trimmedField.isEmpty || problem != nil)
            }
            if let problem { Text(problem).font(.footnote).foregroundStyle(WTheme.negative) }
        } header: {
            Text("Warmup tags · \(tags.count) of \(OutreachRules.warmupTagsMax)")
        } footer: {
            Text("Most warmup tools put a unique code in every warmup email for this. Mail with one anywhere in the subject or text is hidden from the inbox, including mail already there. Case does not matter. Use a code specific enough that ordinary mail never contains it.")
        }
    }

    private func add() {
        guard problem == nil else { return }
        let value = draft.trimmedField
        guard !value.isEmpty else { return }
        tags.append(value)
        draft = ""
    }
}

/// Every timezone the device knows, searchable; a saved one it doesn't know stays visible.
private struct OutreachTimeZonePicker: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String
    @State private var search = ""

    private var zones: [String] {
        let all = ["UTC"] + TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" }
        return search.isEmpty ? all : all.filter { $0.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        List {
            if TimeZone(identifier: selection) == nil {
                Section { Label("Saved: \(selection). Warmbly can't read it, so sends aim at UTC.", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning) }
            }
            ForEach(zones, id: \.self) { zone in
                Button {
                    selection = zone
                    dismiss()
                } label: {
                    HStack {
                        Text(zone.replacingOccurrences(of: "_", with: " ")).foregroundStyle(WTheme.ink)
                        Spacer()
                        if zone == selection { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep) }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(zone == selection ? .isSelected : [])
            }
        }
        .searchable(text: $search, prompt: "Search timezones")
        .navigationTitle("Fallback timezone")
        .navigationBarTitleDisplayMode(.inline)
    }
}

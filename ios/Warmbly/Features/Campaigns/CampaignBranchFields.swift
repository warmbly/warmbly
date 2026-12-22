import SwiftUI

struct CampaignBranchFields: View {
    @Binding var routes: [WorkspaceDocument]
    let targets: [CampaignStep]
    /// The step's own action, which names the cases a switch routes on.
    var action: WorkspaceDocument = [:]

    private var isSwitch: Bool { action.text("type") == "switch" }
    private var cases: [String] {
        isSwitch ? action.strings("switch_cases").map(\.trimmedField).filter { !$0.isEmpty } : []
    }

    var body: some View {
        Section {
            OrderedFields("route", rows: $routes, limit: CampaignBranchRules.maxRoutes, initial: {
                ["branch_id": .string(UUID().uuidString.lowercased()), "target_step_id": .null, "conditions": .array([])]
            }, title: { CampaignBranchRules.routeSummary($0, among: targets) },
               validate: { CampaignBranchRules.routeIssue($0) == nil }) { route in
                CampaignRouteFields(route: route, targets: targets, cases: cases, isSwitch: isSwitch)
            }
            let unrouted = CampaignBranchRules.unroutedCases(cases, routes: routes)
            if !unrouted.isEmpty {
                Button("Add routes for \(unrouted.count) case(s) without one", systemImage: "arrow.triangle.branch") {
                    addCaseRoutes(unrouted)
                }
                .disabled(routes.count + unrouted.count > CampaignBranchRules.maxRoutes)
            }
        } header: {
            Text("Routes")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Routes are checked top to bottom and the first that matches wins. A route with a day window holds the contact until it can tell, before later routes are checked. When nothing matches, or the destination is missing, the contact stops.")
                if !cases.isEmpty {
                    Text("New case routes start at Stop until you choose a step for each.")
                }
                ForEach(CampaignBranchRules.hidden(routes: routes), id: \.self) { note in
                    Label(note, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                }
            }
        }
    }

    /// Case routes go before the first unconditional route so they can still be reached.
    private func addCaseRoutes(_ names: [String]) {
        let added: [WorkspaceDocument] = names.map { name in
            ["branch_id": .string(UUID().uuidString.lowercased()), "target_step_id": .null,
             "conditions": .records([["field": .string("ai_label"), "operator": .string("is"), "label": .string(name)]])]
        }
        let at = routes.firstIndex { $0.rows("conditions").isEmpty } ?? routes.count
        routes.insert(contentsOf: added, at: at)
    }
}

private struct CampaignRouteFields: View {
    @Binding var route: WorkspaceDocument
    let targets: [CampaignStep]
    let cases: [String]
    let isSwitch: Bool

    private static let stopTag = "__stop__"

    private var target: CampaignBranchRules.Target { CampaignBranchRules.target(route, among: targets) }
    private var rules: [WorkspaceDocument] { route.rows("conditions") }
    private var instantOn: Bool { CampaignBranchRules.instantCapable(route) && CampaignBranchRules.instantEffective(route) }

    var body: some View {
        Section {
            Picker("Go to", selection: Binding<String>(
                get: {
                    switch target {
                    case .stop: Self.stopTag
                    case .empty: ""
                    case .step(let id), .missing(let id): id
                    }
                },
                set: { tag in
                    route["target_step_id"] = tag == Self.stopTag ? .null : .string(tag)
                }
            )) {
                Text("Stop the sequence").tag(Self.stopTag)
                switch target {
                case .empty: Text("No step chosen (stops)").tag("")
                case .missing(let id): Text("Step not in this list (stops)").tag(id)
                default: EmptyView()
                }
                ForEach(targets) { step in
                    Text("\(step.position ?? 0). \(StepMeta.title(step))").tag(step.id)
                }
            }
        } header: {
            Text("Destination")
        } footer: {
            Text(destinationNote)
        }
        Section {
            OrderedFields("condition", rows: $route.rows("conditions"), limit: CampaignBranchRules.maxConditions, initial: {
                ["field": .string("opened"), "operator": .string("within_days"), "value": .integer(CampaignBranchRules.defaultWithinDays)]
            }, title: { CampaignBranchRules.summary($0) }, validate: { CampaignBranchRules.issue($0) == nil }) { rule in
                CampaignRuleFields(data: rule, cases: cases, isSwitch: isSwitch)
            }
        } header: {
            Text("Match all of these")
        } footer: {
            Text(rules.isEmpty
                 ? "No conditions: everyone who reaches this route takes it, so it belongs last."
                 : "Every condition has to hold. A condition with a day window waits until the window closes or the signal arrives.")
        }
        if CampaignBranchRules.instantCapable(route) {
            Section {
                Toggle("Move on the moment it happens", isOn: Binding(
                    get: { CampaignBranchRules.instantEffective(route) },
                    // Absent already means on, so turning it back on restores the saved shape.
                    set: { on in route["instant"] = on ? nil : .bool(false) }
                ))
                if route["instant"] == nil {
                    Text("On by default for this kind of route.").font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("Timing")
            } footer: {
                Text(instantNote)
            }
        }
        if let issue = CampaignBranchRules.routeIssue(route) {
            Section {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
            }
        }
    }

    private var destinationNote: String {
        switch target {
        case .stop: return String(localized: "Contacts who match leave the sequence here.")
        case .empty, .missing:
            return String(localized: "This route points to a step that no longer exists or can't be chosen here. Contacts who match stop; choose a step to send them on.")
        case .step:
            return instantOn
                ? String(localized: "Contacts who match go to this step straight away, without its usual wait.")
                : String(localized: "Contacts who match go to this step after its wait.")
        }
    }

    private var instantNote: String {
        let fields = Set(rules.map { $0.text("field") })
        var parts = [String(localized: "On: as soon as the reply is tagged, or the open or click is tracked, the contact moves to the destination and its action steps run right away, skipping the destination's wait. Off: the route is checked at the next step boundary and the destination keeps its wait. Emails on the path still send within the campaign's schedule and sending windows.")]
        if rules.contains(where: { $0.text("operator") == "within_days" }) {
            parts.append(String(localized: "It only fires if the signal arrives inside the day window."))
        }
        if fields.contains("opened") {
            parts.append(String(localized: "Opens only count with open tracking on, and mail apps that preload or block images make them approximate."))
        }
        if fields.contains("reply_intent") {
            parts.append(String(localized: "Reply intent needs automatic inbox tagging; a reply it couldn't tag with confidence takes a later route."))
        }
        if !fields.isDisjoint(with: ["reply_positive", "reply_negative", "reply_neutral", "reply_automated", "reply_intent"]) {
            parts.append(String(localized: "A reply runs the route of the email it answers. With stop on reply on, the rest of the sequence stops while this reply route still runs; auto-replies and out-of-office messages don't count as a reply."))
        }
        return parts.joined(separator: " ")
    }
}

private struct CampaignRuleFields: View {
    @Binding var data: WorkspaceDocument
    let cases: [String]
    let isSwitch: Bool
    /// The rule as opened, so switching back to its signal restores it exactly.
    @State private var original: WorkspaceDocument?

    private var field: String { data.text("field") }
    private var shape: CampaignBranchRules.Shape { CampaignBranchRules.shape(field) }

    var body: some View {
        Section {
            Picker("Signal", selection: Binding<String>(get: { field }, set: change)) {
                if shape == .unknown {
                    Text(field.isEmpty ? "Choose" : "\(field) (not known to this app)").tag(field)
                }
                ForEach(CampaignBranchRules.groups, id: \.self) { group in
                    Section(group) {
                        ForEach(CampaignBranchRules.signals.filter { $0.group == group && offered($0.id) }, id: \.id) { signal in
                            Text(signal.label).tag(signal.id)
                        }
                    }
                }
            }
            .pickerStyle(.navigationLink)
        } footer: {
            Text("Changing the signal keeps what still applies; switching back restores this condition as it was.")
        }
        switch shape {
        case .window: window
        case .random: random
        case .intent: intent
        case .caseLabel: caseLabel
        case .replyClass:
            Section {} footer: { Text(replyNote) }
        case .socialState:
            Section {} footer: { Text(socialStateNote) }
        case .unknown:
            Section {
                WorkspaceFacts(record: data, keys: data.keys.sorted())
            } footer: {
                Text("This app doesn't know this signal, so it's kept exactly as saved.")
            }
        }
        if let issue = CampaignBranchRules.issue(data) {
            Section {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
            }
        }
    }

    private func offered(_ id: String) -> Bool {
        id != "ai_label" || isSwitch || field == "ai_label"
    }

    private func change(_ next: String) {
        guard next != field else { return }
        if original == nil { original = data }
        if let original, next == original.text("field") {
            data = original
        } else {
            data = CampaignBranchRules.converted(data, to: next, cases: cases)
        }
    }

    private var value: Binding<Int?> {
        Binding(get: { CampaignBranchRules.number(data) }, set: { data["value"] = $0.map(WorkspaceValue.integer) })
    }

    @ViewBuilder private var window: some View {
        let op = data.text("operator")
        Section {
            Picker("Checked", selection: Binding<String>(get: { op }, set: { next in
                data["operator"] = .string(next)
                if next == "within_days", !(1...CampaignBranchRules.maxWithinDays).contains(CampaignBranchRules.number(data) ?? 0) {
                    data["value"] = .integer(CampaignBranchRules.defaultWithinDays)
                }
            })) {
                Text("Within a number of days").tag("within_days")
                Text("Any time, when they reach this route").tag("ever")
                if op == "always" { Text("Any time (saved as always)").tag("always") }
                if !CampaignBranchRules.knownOperators.contains(op) { Text(op.isEmpty ? "Choose" : op).tag(op) }
            }
            if op == "within_days" {
                CampaignBoundedNumber(title: "Days after the step", range: 1...CampaignBranchRules.maxWithinDays, value: value)
            }
            if field.hasSuffix("social_replied") {
                let channel = data.text("channel")
                Picker("Network", selection: Binding<String>(get: { channel }, set: { data["channel"] = $0.isEmpty ? nil : .string($0) })) {
                    Text("Any network").tag("")
                    ForEach(CampaignBranchRules.channels, id: \.0) { Text($0.1).tag($0.0) }
                    if !channel.isEmpty && !CampaignBranchRules.channels.contains(where: { $0.0 == channel }) {
                        Text("\(channel) (not supported)").tag(channel)
                    }
                }
            }
        } header: {
            Text("When")
        } footer: {
            Text(windowNote(op))
        }
    }

    private func windowNote(_ op: String) -> String {
        let negative = field.hasPrefix("not_")
        var note: String
        if op == "within_days" {
            let days = CampaignBranchRules.number(data) ?? 0
            note = negative
                ? String(localized: "Waits \(days) day(s) after the step, then matches if it still hasn't happened.")
                : String(localized: "Matches as soon as it happens within \(days) day(s) of the step; after that this condition fails.")
        } else {
            note = negative
                ? String(localized: "Checked once, when the contact reaches this route: matches if it hasn't happened by then.")
                : String(localized: "Checked once, when the contact reaches this route, with no waiting.")
        }
        if field.hasSuffix("opened") {
            note += String(localized: " Opens only count with open tracking on, and some mail apps preload or block images.")
        }
        if field.hasSuffix("social_replied") {
            note += String(localized: " A reply on any network stops the contact's other social steps and emails, as an email reply does.")
        }
        if field == "replied" || field == "not_replied" {
            note += String(localized: " Only a human reply counts; auto-replies and out-of-office messages don't.")
        }
        return note
    }

    @ViewBuilder private var random: some View {
        Section {
            CampaignBoundedNumber(title: "Percent of contacts", range: 1...99, value: value)
        } header: {
            Text("Share")
        } footer: {
            Text("Each contact always gets the same answer for this route, so the split is stable. Everyone else carries on to the next route.")
        }
    }

    @ViewBuilder private var intent: some View {
        let label = data.text("label")
        Section {
            Picker("Intent", selection: Binding<String>(get: { label }, set: { data["label"] = .string($0) })) {
                if !CampaignBranchRules.intents.contains(where: { $0.0 == label }) {
                    Text(label.isEmpty ? "Choose" : "\(label) (not in this app's list)").tag(label)
                }
                ForEach(CampaignBranchRules.intents, id: \.0) { Text($0.1).tag($0.0) }
            }
            .pickerStyle(.navigationLink)
        } header: {
            Text("Reply intent")
        } footer: {
            Text("Matches when automatic inbox tagging read the contact's reply as this intent with enough confidence. It needs inbox tagging on; an untagged reply takes a later route.")
        }
    }

    @ViewBuilder private var caseLabel: some View {
        let label = data.text("label")
        Section {
            if cases.isEmpty {
                TextField("Case name", text: $data.string("label"))
            } else {
                Picker("Case", selection: Binding<String>(get: { label }, set: { data["label"] = .string($0) })) {
                    if !cases.contains(where: { $0.lowercased() == label.trimmedField.lowercased() }) {
                        Text(label.trimmedField.isEmpty ? "Choose" : "\(label) (not a case now)").tag(label)
                    }
                    ForEach(cases, id: \.self) { Text($0).tag($0) }
                }
            }
        } header: {
            Text("Switch case")
        } footer: {
            Text(isSwitch
                 ? "Matches the case the switch picked, ignoring capitals. Add, rename or remove cases in the step's action."
                 : "This step isn't a switch, so nothing picks a case and this route never matches.")
        }
    }

    private var replyNote: String {
        switch field {
        case "reply_automated": String(localized: "Matches when the contact's reply is an auto-reply or out-of-office message, not a human reply.")
        default: String(localized: "Matches when the contact's reply was classified this way. Pair it with action steps such as create deal or notify.")
        }
    }

    private var socialStateNote: String {
        switch field {
        case "social_invite_pending": String(localized: "Matches when the LinkedIn invite this campaign sent is still waiting for an answer as the contact reaches this route.")
        case "social_open_profile": String(localized: "Matches when the contact has a LinkedIn Open Profile, so an InMail reaches them without using a credit. The profile check can take up to a day.")
        default: String(localized: "Matches when the contact has no LinkedIn Open Profile. The profile check can take up to a day.")
        }
    }
}

/// A whole number typed or stepped within the server's bounds; an empty field stays empty so the issue shows.
private struct CampaignBoundedNumber: View {
    let title: String
    let range: ClosedRange<Int>
    @Binding var value: Int?

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                TextField(title, value: $value, format: .number.grouping(.never))
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 72)
                Stepper(title, value: Binding(
                    get: { min(max(value ?? range.lowerBound, range.lowerBound), range.upperBound) },
                    set: { value = $0 }
                ), in: range)
                .labelsHidden()
            }
        }
        .accessibilityValue(value.map { "\($0)" } ?? String(localized: "Empty"))
    }
}

struct CampaignActionFields: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var data: WorkspaceDocument
    /// What each type held before switching away, so switching back loses nothing.
    @State private var stash: [String: WorkspaceDocument] = [:]
    @State private var socialAvailable = false

    private static let labels: [String: String] = [
        "add_tag": "Add contact label", "remove_tag": "Remove contact label", "add_to_segment": "Add to segment",
        "remove_from_segment": "Remove from segment", "label_email": "Label the conversation", "unsubscribe": "Unsubscribe",
        "notify": "Notify", "create_task": "Create task", "create_deal": "Create deal", "move_deal_stage": "Move deal stage",
        "run_automation": "Run automation", "fire_event": "Fire event", "switch": "Switch into cases", "social": "Social step",
        "end": "End the sequence", "ai_step": "AI agent"
    ]

    private var kinds: [String] {
        let current = data.text("type")
        // A restricted member may only end the flow; the server refuses actions that reach outside the campaign.
        if env.session.restricted {
            return current.isEmpty || current == "end" ? ["end"] : ["end", current]
        }
        var kinds = ["add_tag", "remove_tag", "add_to_segment", "remove_from_segment", "label_email",
                     "unsubscribe", "notify", "create_task", "create_deal", "move_deal_stage",
                     "run_automation", "fire_event", "switch"]
        if socialAvailable || current == "social" { kinds.append("social") }
        kinds.append("end")
        if env.session.can(.useAI) || current == "ai_step" { kinds.append("ai_step") }
        return kinds
    }

    var body: some View {
        Section("Action") {
            Picker("Action", selection: Binding<String>(get: { data.text("type") }, set: select)) {
                Text("Choose").tag("")
                ForEach(kinds, id: \.self) { Text(Self.labels[$0] ?? $0.workspaceLabel).tag($0) }
            }
            switch data.text("type") {
            case "add_tag", "remove_tag": WorkspaceFields(data: $data, fields: [.init("category_id", "Contact label", .one(.labels))])
            case "add_to_segment", "remove_from_segment": WorkspaceFields(data: $data, fields: [.init("segment_id", "Segment", .one(.segments))])
            case "label_email": WorkspaceFields(data: $data, fields: [.init("label_ids", "Inbox labels", .many(.labels))])
            case "create_task":
                WorkspaceFields(data: $data, fields: [
                    .init("task_title", "Task title"), .init("task_type", "Type", .choice(["general", "call", "email", "meeting"])),
                    .init("task_priority", "Priority", .choice(["low", "medium", "high", "urgent"])),
                    .init("task_assigned_to", "Assignee", .one(.members)), .init("task_assigned_team_id", "Team", .one(.teams)),
                    .init("task_due_offset_days", "Days until due", .number)
                ])
            case "create_deal", "move_deal_stage":
                WorkspaceDealStage(data: $data, pipeline: "deal_pipeline_id", stage: "deal_stage_id")
                if data.text("type") == "create_deal" {
                    WorkspaceFields(data: $data, fields: [
                        .init("deal_name", "Name"), .init("deal_value", "Value", .decimal), .init("deal_currency", "Currency")
                    ])
                }
            case "run_automation":
                WorkspaceFields(data: $data, fields: [.init("automation_id", "Automation", .one(.automations))])
                WorkspacePairs(values: $data.rows("automation_values"), noun: "input")
            case "fire_event":
                WorkspaceFields(data: $data, fields: [.init("event_name", "Event name")])
                WorkspacePairs(values: $data.rows("event_fields"))
            case "ai_step", "switch": decision
            default: EmptyView()
            }
        }
        .task(id: env.session.currentOrgID) { await loadSocialStatus() }
        if data.text("type") == "social" {
            SocialStepFields(data: $data.object("social"))
        }
    }

    private func select(_ next: String) {
        let current = data.text("type")
        guard next != current else { return }
        if !current.isEmpty { stash[current] = data }
        if let saved = stash[next] {
            data = saved
        } else if next == "social" {
            data = ["type": .string("social"), "social": .object(CampaignSocialRules.defaults(channel: "linkedin", action: "message"))]
        } else {
            data = ["type": .string(next)]
        }
    }

    /// Social steps are offered where the workspace has social accounts available, as on the web.
    private func loadSocialStatus() async {
        guard !env.session.restricted, env.session.can(.manageEmails) else { socialAvailable = false; return }
        let status: WorkspaceDocument? = try? await env.api.get("social/status")
        socialAvailable = status?.flag("available") ?? false
    }

    @ViewBuilder private var decision: some View {
        if data.text("type") == "switch" {
            WorkspaceFields(data: $data, fields: [
                .init("switch_on", "Decide using", .options([("value", "Field value"), ("ai", "AI")])),
                .init("switch_cases", "Case names", .strings)
            ])
            Text("Each case gets its own route below; add them with the routes button, then choose where each goes.")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            WorkspaceFields(data: $data, fields: [
                .init("ai_allowed_actions", "Allowed actions", .multi(["add_tag", "remove_tag", "label_email", "unsubscribe", "create_task", "create_deal", "move_deal_stage"])),
                .init("ai_allow_create_tags", "Allow new labels", .toggle)
            ])
        }
        if data.text("switch_on") == "value" {
            WorkspaceFields(data: $data, fields: [.init("switch_value", "Field template")])
            Text("Free: the template is filled in for each contact and matched to the case names, with no AI call.")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            WorkspaceFields(data: $data, fields: [
                .init("ai_instruction", "Instructions", .long), .init("ai_web_search", "Search the web", .toggle),
                .init("ai_thinking", "Use a reasoning model", .toggle), .init("ai_no_engagement", "Exclude engagement", .toggle),
                .init("ai_no_replies", "Exclude replies", .toggle)
            ])
            Text("Runs once per contact who reaches this step while the campaign is active, charged by AI usage. Web search adds a search charge when it finds results, and a reasoning model costs more. Saving the step runs nothing.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(Self.issues(data), id: \.self) { issue in
            Label(issue, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.negative)
        }
    }

    /// Why the server refuses this action on save (repository.validateActionConfig), empty when it accepts it.
    static func issues(_ action: WorkspaceDocument) -> [String] {
        var out: [String] = []
        let type = action.text("type")
        if type == "switch" || type == "ai_step" {
            if action.text("ai_instruction").utf8.count > 4000 { out.append(String(localized: "Shorten the instructions to 4,000 characters.")) }
        }
        switch type {
        case "switch":
            if !["", "ai", "value"].contains(action.text("switch_on")) { out.append(String(localized: "Choose how the switch decides.")) }
            if action.text("switch_value").utf8.count > 500 { out.append(String(localized: "Shorten the field template to 500 characters.")) }
            let cases = action["switch_cases"]?.items.map(\.text) ?? []
            if cases.count > 20 { out.append(String(localized: "A switch takes at most 20 cases.")) }
            var seen: Set<String> = []
            for name in cases {
                let key = name.trimmedField.lowercased()
                if key.isEmpty || name.utf8.count > CampaignBranchRules.maxCaseLabelBytes || seen.contains(key) {
                    out.append(String(localized: "Each case needs its own name of up to \(CampaignBranchRules.maxCaseLabelBytes) characters."))
                    break
                }
                seen.insert(key)
            }
        case "ai_step":
            if action.strings("ai_allowed_actions").count > 12 { out.append(String(localized: "Allow at most 12 actions.")) }
        case "social":
            if action["social"] != nil { out += CampaignSocialRules.issues(action.object("social")) }
        default:
            break
        }
        return out
    }

    /// What saves but would not run yet.
    static func warnings(_ action: WorkspaceDocument) -> [String] {
        guard action.text("type") == "social", action["social"] != nil else { return [] }
        return CampaignSocialRules.incomplete(action.object("social")).map { [$0] } ?? []
    }
}

struct WorkspaceDealStage: View {
    @Binding var data: WorkspaceDocument
    var pipeline = "pipeline_id"
    var stage = "stage_id"

    var body: some View {
        WorkspaceSelection(title: "Pipeline", source: .pipelines, selected: $data.singleID(pipeline))
            .onChange(of: data.text(pipeline)) { data[stage] = nil }
        if !data.text(pipeline).isEmpty {
            WorkspaceSelection(title: "Stage", source: .init(query: .init("crm/pipelines/\(data.text(pipeline))", key: "stages")),
                               selected: $data.singleID(stage))
                .id(data.text(pipeline))
        }
    }
}

struct SocialStepFields: View {
    @Binding var data: WorkspaceDocument
    /// Earlier channel and action combinations, so switching back restores what was written.
    @State private var stash: [String: WorkspaceDocument] = [:]
    /// The voice note as opened, so a recording dropped by switching modes can be put back.
    @State private var openedVoice: WorkspaceDocument?
    @State private var showFallback = false

    private var channelID: String { data.text("channel") }
    private var actionID: String { data.text("action") }
    private var spec: CampaignSocialRules.Channel? { CampaignSocialRules.channel(channelID) }
    private var offered: Bool { spec?.actions.contains(actionID) ?? false }

    var body: some View {
        Section {
            Picker("Network", selection: Binding<String>(get: { channelID }, set: { next in
                let actions = CampaignSocialRules.channel(next)?.actions ?? []
                let action = actions.contains(actionID) ? actionID : actions.contains("message") ? "message" : actions.first ?? actionID
                pick(channel: next, action: action)
            })) {
                if spec == nil { Text(channelID.isEmpty ? "Choose" : "\(channelID) (not supported)").tag(channelID) }
                ForEach(CampaignSocialRules.channels, id: \.id) { Text($0.label).tag($0.id) }
            }
            Picker("Action", selection: Binding<String>(get: { actionID }, set: { pick(channel: channelID, action: $0) })) {
                if !offered {
                    Text(actionID.isEmpty ? "Choose" : "\(CampaignSocialRules.actionLabel(actionID)) (not on \(CampaignSocialRules.channelLabel(channelID)))").tag(actionID)
                }
                ForEach(spec?.actions ?? [], id: \.self) { id in
                    VStack(alignment: .leading) {
                        Text(CampaignSocialRules.actionLabel(id))
                        if let hint = CampaignSocialRules.action(id)?.hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
                    }
                    .tag(id)
                }
            }
            .pickerStyle(.navigationLink)
            if let detail = CampaignSocialRules.action(actionID)?.detail {
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Social step")
        } footer: {
            Text(actionFooter)
        }
        if let spec { copy(spec) }
        if let spec, CampaignSocialRules.hasVariants(actionID) { variants(spec) }
        Section {
            Picker("A contact we can't reach", selection: Binding<String>(get: { data.text("if_missing") }, set: { data["if_missing"] = .string($0) })) {
                if data.text("if_missing").isEmpty { Text("Skips this step (default)").tag("") }
                Text("Skips this step and carries on").tag("skip")
                Text("Leaves the campaign").tag("stop")
                if !["", "skip", "stop"].contains(data.text("if_missing")) { Text(data.text("if_missing")).tag(data.text("if_missing")) }
            }
        } header: {
            Text("Unreachable contacts")
        } footer: {
            Text(spec?.consent == true
                 ? "\(spec?.label ?? "") only reaches contacts with a consent basis recorded for it, on the contact's Social tab or in an import, and a contact with no handle or consent counts as unreachable. A contact who replies STOP is opted out."
                 : "A contact with no \(CampaignSocialRules.channelLabel(channelID)) handle counts as unreachable.")
        }
        let issues = CampaignSocialRules.issues(data)
        let pending = CampaignSocialRules.incomplete(data)
        if !issues.isEmpty || pending != nil {
            Section {
                ForEach(issues, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
                if let pending { Label(pending, systemImage: "clock").foregroundStyle(WTheme.warning) }
            } footer: {
                Text("Red items block saving. A step with nothing to send can be saved as a draft but won't run.")
            }
        }
    }

    private var actionFooter: String {
        let name = CampaignSocialRules.channelLabel(channelID)
        var text = String(localized: "Only actions \(name) offers are listed.")
        if let spec {
            let elsewhere = CampaignSocialRules.actions.filter { !spec.actions.contains($0.id) }
                .map { "\($0.label) (\(CampaignSocialRules.offering($0.id).joined(separator: ", ")))" }
            if !elsewhere.isEmpty { text += String(localized: " Elsewhere: \(elsewhere.joined(separator: "; ")).") }
        }
        if actionID == "message" && channelID == "linkedin" { text += String(localized: " On LinkedIn a message reaches 1st-degree connections only.") }
        text += String(localized: " It runs from one of the campaign's \(name) accounts, within that account's daily limits and working hours, and the account that first talks to a contact keeps them. Choosing an action here runs nothing; it runs for contacts who reach this step while the campaign is active.")
        return text
    }

    private func pick(channel: String, action: String) {
        guard channel != channelID || action != actionID else { return }
        stash["\(channelID)/\(actionID)"] = data
        if let saved = stash["\(channel)/\(action)"] {
            data = saved
        } else {
            data = CampaignSocialRules.switched(data, channel: channel, action: action)
        }
    }

    private func hasText(_ keys: [String]) -> Bool { keys.contains { !data.text($0).isEmpty } }

    @ViewBuilder private func copy(_ spec: CampaignSocialRules.Channel) -> some View {
        let bodyMax = actionID == "inmail" ? spec.inmailBodyMax : spec.messageMax
        let fallback = showFallback || hasText(["fallback_note", "fallback_body", "fallback_subject"])
        switch actionID {
        case "invite":
            Section {
                CampaignSocialText(title: "Note", text: $data.string("note"), max: spec.inviteNoteMax)
                if fallback { CampaignSocialText(title: "Fallback note", text: $data.string("fallback_note"), max: spec.inviteNoteMax) }
                else { Button("Add a fallback for missing variables", systemImage: "plus") { showFallback = true } }
            } header: {
                Text("Invitation")
            } footer: {
                Text("Leave the note empty to send the request without one. The count is as written; variables usually render shorter, and the server accepts up to twice the limit as written. The fallback goes to a contact missing a variable.")
            }
        case "message", "inmail":
            Section {
                if actionID == "inmail" {
                    CampaignSocialText(title: "Subject", text: $data.string("subject"), max: spec.inmailSubjectMax, long: false)
                }
                CampaignSocialText(title: "Message", text: $data.string("body"), max: bodyMax)
                if fallback {
                    if actionID == "inmail" {
                        CampaignSocialText(title: "Fallback subject", text: $data.string("fallback_subject"), max: spec.inmailSubjectMax, long: false)
                    }
                    CampaignSocialText(title: "Fallback message", text: $data.string("fallback_body"), max: bodyMax)
                } else {
                    Button("Add a fallback for missing variables", systemImage: "plus") { showFallback = true }
                }
            } header: {
                Text(actionID == "inmail" ? "InMail" : "Message")
            } footer: {
                Text("Variables such as {{.FirstName}} fill in per contact. The fallback goes instead to a contact missing one; leave it empty to skip them.")
            }
        case "like_post":
            Section {
                if spec.reactions.count > 1 {
                    let reaction = data.text("reaction")
                    Picker("Reaction", selection: Binding<String>(get: { reaction }, set: { data["reaction"] = $0.isEmpty ? nil : .string($0) })) {
                        Text("Like (default)").tag("")
                        ForEach(spec.reactions, id: \.self) { Text(CampaignSocialRules.reactionLabels[$0] ?? $0.workspaceLabel).tag($0) }
                        if !reaction.isEmpty && !spec.reactions.contains(reaction) { Text("\(reaction) (not offered)").tag(reaction) }
                    }
                }
                postAge(spec)
            } header: {
                Text("Post")
            } footer: {
                Text("A contact with no post that recent skips this step. 0 days means any age.")
            }
        case "comment_post":
            Section {
                comments(spec)
                postAge(spec)
            } header: {
                Text("Comments")
            } footer: {
                Text("One of these is picked for each contact. A contact with no post that recent skips this step; 0 days means any age.")
            }
        case "voice_note":
            Section {
                SocialVoiceFields(data: $data.object("voice"), channel: channelID)
                if let openedVoice, !openedVoice.text("audio_id").isEmpty,
                   data.object("voice").text("audio_id") != openedVoice.text("audio_id") {
                    Button("Put back the recording this step had", systemImage: "arrow.uturn.backward") {
                        data["voice"] = .object(openedVoice)
                    }
                }
            } header: {
                Text("Voice note")
            } footer: {
                Text("A \(spec.label) voice note is at most \(spec.voiceSeconds) seconds. A written script is read in the sending account's own voice, which needs a voice set up for that account in GraphKit.")
            }
            .onAppear { if openedVoice == nil { openedVoice = data.object("voice") } }
        case "endorse":
            Section {
                let skills = data.int("max_skills")
                Picker("Skills to endorse", selection: Binding<Int>(get: { skills }, set: { data["max_skills"] = .integer($0) })) {
                    if !(1...3).contains(skills) { Text(skills == 0 ? "Not set (1)" : "\(skills)").tag(skills) }
                    ForEach(1...3, id: \.self) { Text("\($0)").tag($0) }
                }
            } footer: {
                Text("Up to 3 of the contact's top skills. Only 1st-degree connections can be endorsed; others skip this step.")
            }
        default:
            EmptyView()
        }
    }

    private func postAge(_ spec: CampaignSocialRules.Channel) -> some View {
        CampaignBoundedNumber(title: "Latest post within (days)", range: 0...max(spec.postAgeMax, 0), value: Binding(
            get: { data["post_age_days"] == nil ? 0 : data.int("post_age_days") },
            set: { data["post_age_days"] = $0.map(WorkspaceValue.integer) }
        ))
    }

    private var commentList: [String] { data["comments"]?.items.map(\.text) ?? [] }

    @ViewBuilder private func comments(_ spec: CampaignSocialRules.Channel) -> some View {
        let list = commentList
        ForEach(Array(list.enumerated()), id: \.offset) { index, _ in
            HStack(alignment: .top) {
                CampaignSocialText(title: "Comment \(index + 1)", text: Binding(
                    get: { commentList.indices.contains(index) ? commentList[index] : "" },
                    set: { text in
                        var next = commentList
                        guard next.indices.contains(index) else { return }
                        next[index] = text
                        data["comments"] = .strings(next)
                    }
                ), max: spec.commentMax)
                Button("Remove comment \(index + 1)", systemImage: "minus.circle", role: .destructive) {
                    var next = commentList
                    guard next.indices.contains(index) else { return }
                    next.remove(at: index)
                    data["comments"] = .strings(next)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .frame(minWidth: 44, minHeight: 44)
            }
        }
        Button("Add a comment", systemImage: "plus") { data["comments"] = .strings(commentList + [""]) }
            .disabled(list.count >= CampaignSocialRules.maxComments)
    }

    @ViewBuilder private func variants(_ spec: CampaignSocialRules.Channel) -> some View {
        let rows = data.rows("variants")
        let used = rows.reduce(0) { $0 + $1.int("weight") }
        Section {
            if !rows.isEmpty {
                LabeledContent("Version \(CampaignSocialRules.baseVariant.uppercased()) (the copy above)", value: "\(max(0, 100 - used))%")
            }
            OrderedFields("version", rows: $data.rows("variants"), limit: CampaignSocialRules.maxVariants, initial: {
                let taken = Set(rows.map { $0.text("id") })
                let id = "bcdefghij".map { String($0) }.first { !taken.contains($0) } ?? "v\(rows.count + 2)"
                return ["id": .string(id), "weight": .integer(max(0, min(100 - used, 100 / (rows.count + 2))))]
            }, title: { row in
                String(localized: "Version \(row.text("id").uppercased()) · \(row.int("weight"))%")
            }, validate: { CampaignSocialRules.variantIssue($0, spec: spec, action: actionID, taken: [CampaignSocialRules.baseVariant]) == nil }) { row in
                CampaignVariantFields(data: row, spec: spec, action: actionID)
            }
            if !rows.isEmpty {
                let winner = data.text("winner")
                Picker("Send", selection: Binding<String>(get: { winner }, set: { data["winner"] = $0.isEmpty ? nil : .string($0) })) {
                    Text("Split by share").tag("")
                    Text("Version \(CampaignSocialRules.baseVariant.uppercased()) to everyone").tag(CampaignSocialRules.baseVariant)
                    ForEach(rows.map { $0.text("id") }.filter { !$0.isEmpty }, id: \.self) { Text("Version \($0.uppercased()) to everyone").tag($0) }
                    if !winner.isEmpty && winner != CampaignSocialRules.baseVariant && !rows.contains(where: { $0.text("id") == winner }) {
                        Text("\(winner) (removed)").tag(winner)
                    }
                }
            }
        } header: {
            Text("Versions")
        } footer: {
            Text(used > 100
                 ? "The shares add up to more than 100%, so the main copy gets none and versions are drawn by their relative share."
                 : "Up to \(CampaignSocialRules.maxVariants) extra versions. Parts a version leaves empty use the main copy, and each contact keeps the version they were given.")
        }
    }
}

private struct CampaignVariantFields: View {
    @Binding var data: WorkspaceDocument
    let spec: CampaignSocialRules.Channel
    let action: String

    var body: some View {
        Section {
            TextField("Name", text: $data.string("id"))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            CampaignBoundedNumber(title: "Share (%)", range: 0...100, value: Binding(
                get: { data["weight"] == nil ? nil : data.int("weight") },
                set: { data["weight"] = $0.map(WorkspaceValue.integer) }
            ))
        } footer: {
            Text("A short name, up to \(CampaignSocialRules.variantIDMax) characters. The main copy is version \(CampaignSocialRules.baseVariant).")
        }
        Section {
            switch action {
            case "invite":
                CampaignSocialText(title: "Note", text: $data.string("note"), max: spec.inviteNoteMax)
            case "inmail":
                CampaignSocialText(title: "Subject", text: $data.string("subject"), max: spec.inmailSubjectMax, long: false)
                CampaignSocialText(title: "Message", text: $data.string("body"), max: spec.inmailBodyMax)
            default:
                CampaignSocialText(title: "Message", text: $data.string("body"), max: spec.messageMax)
            }
        } footer: {
            Text("Leave a part empty to use the main copy.")
        }
        if let issue = CampaignSocialRules.variantIssue(data, spec: spec, action: action, taken: [CampaignSocialRules.baseVariant]) {
            Section { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
        }
    }
}

/// Social copy with a live count against the network's limit, counted as the server does.
private struct CampaignSocialText: View {
    let title: String
    @Binding var text: String
    let max: Int
    var long = true

    var body: some View {
        let count = CampaignSocialRules.runes(text)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                if max > 0 {
                    Text("\(count)/\(max)").font(.caption.monospacedDigit())
                        .foregroundStyle(count > max ? WTheme.negative : .secondary)
                        .accessibilityLabel("\(count) of \(max) characters")
                }
            }
            TextField(title, text: $text, axis: .vertical).lineLimit(long ? 3...12 : 1...3)
        }
        .padding(.vertical, 4)
    }
}

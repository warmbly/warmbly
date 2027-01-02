import SwiftUI

enum AutomationRunFormat {
    static func date(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    static func duration(_ run: WorkspaceDocument) -> TimeInterval? {
        guard let start = date(run.text("started_at")), let end = date(run.text("finished_at")) else { return nil }
        return max(0, end.timeIntervalSince(start))
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        seconds < 1 ? "\(Int((seconds * 1000).rounded())) ms" : String(format: "%.1f s", seconds)
    }

    static func statusTone(_ status: String) -> Tone {
        switch status {
        case "success": .emerald
        case "error": .rose
        case "running": .sky
        default: .slate
        }
    }

    static func statusLabel(_ status: String) -> String {
        switch status {
        case "success": "Succeeded"
        case "error": "Failed"
        case "running": "Running"
        case "branch_true": "Yes"
        case "branch_false": "No"
        case "skipped": "Skipped"
        default: status.workspaceLabel
        }
    }

    /// Preview values a person may read: no credentials, and no webhook or callback addresses.
    static func readable(_ preview: WorkspaceDocument) -> [(String, String)] {
        WorkspaceRedaction.clean(preview).keys.sorted().compactMap { key in
            let lower = key.lowercased()
            if lower.contains("url") || lower.contains("webhook") || lower.contains("endpoint") { return (key.workspaceLabel, "Hidden") }
            guard let value = WorkspaceRedaction.clean(preview)[key] else { return nil }
            let text = value.text.isEmpty ? value.strings.joined(separator: ", ") : value.text
            return text.isEmpty ? nil : (key.workspaceLabel, text)
        }
    }
}

/// One node's outcome, in a test or a past run.
struct AutomationNodeResultRow: View {
    let result: WorkspaceDocument
    let graph: AutomationGraph
    let trigger: String
    /// A test previews actions instead of performing them, except AI steps.
    var test = false

    var body: some View {
        let status = result.text("status")
        let id = result.text("node_id")
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: symbol(status)).foregroundStyle(AutomationRunFormat.statusTone(status).color).accessibilityHidden(true)
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(status == "skipped" ? WTheme.inkTertiary : WTheme.ink)
                Spacer(minLength: 4)
                Text(statusLabel(status)).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            if result.text("type") == "condition", !result.text("label").isEmpty {
                Text(result.text("label")).font(.footnote).foregroundStyle(.secondary)
            }
            if !result.text("error").isEmpty {
                Text(result.text("error")).font(.footnote).foregroundStyle(WTheme.negative).textSelection(.enabled)
            }
            let preview = AutomationRunFormat.readable(result.object("preview"))
            if !preview.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(preview, id: \.0) { key, value in
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(key).foregroundStyle(.secondary)
                            Text(value).foregroundStyle(WTheme.ink).lineLimit(4).textSelection(.enabled)
                        }
                        .font(.footnote)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WTheme.fill, in: RoundedRectangle(cornerRadius: 8))
            }
            if graph.node(id) == nil, !id.isEmpty, result.text("type") != "trigger" {
                Text("This step has since been removed.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func statusLabel(_ status: String) -> String {
        if test, status == "success", result.text("type") == "action", !AutomationVocabulary.isAI(result.text("action")) { return "Previewed" }
        if test, status == "success", AutomationVocabulary.isAI(result.text("action")) { return "Ran" }
        return AutomationRunFormat.statusLabel(status)
    }

    private var title: String {
        let id = result.text("node_id")
        if graph.node(id) != nil { return graph.numbered(id, trigger: trigger) }
        switch result.text("type") {
        case "trigger": return "Trigger"
        case "condition": return "Condition"
        default: return result.text("label", AutomationVocabulary.actionLabel(result.text("action")))
        }
    }

    private func symbol(_ status: String) -> String {
        switch status {
        case "error": "xmark.circle.fill"
        case "skipped": "circle.dashed"
        case "branch_false": "arrow.turn.down.right"
        case "branch_true": "checkmark.circle.fill"
        default: "checkmark.circle.fill"
        }
    }
}

// MARK: - Test run

/// The path a test took, with the saved graph it ran on, for highlighting the canvas only while it matches.
struct AutomationTestPath {
    let statuses: [String: String]
    let graph: AutomationGraph
}

/// A dry run of the saved automation against a sample event: actions are previewed, AI steps call the model and are charged.
struct AutomationTestRun: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env
    let id: String
    /// The builder's draft, for saving first and for offering a newer saved version without losing edits.
    let draft: AutomationDraft?
    let canSave: Bool
    let show: (AutomationTestPath) -> Void
    @State private var charge: AutomationTestCharge
    @State private var subject: AutomationTestSubject?
    @State private var loadIssue: String?
    @State private var loads = 0
    /// A newer saved version met while sending; nothing ran against either.
    @State private var newer = false
    @State private var sample: WorkspaceDocument = [:]
    @State private var sampleTrigger = ""
    @State private var skipped: Set<String> = []
    @State private var asked: Ask?
    /// The kept attempt the open "start fresh" confirmation names.
    @State private var reconcilingKey: String?
    @State private var action = WorkspaceAction()

    /// The exact test the member is asked about, fixed when it was asked.
    struct Ask {
        let subject: AutomationTestSubject
        let inputs: AutomationTestInputs
        let body: Data
        let charged: [String]
        /// The tap the rendered button stood for: a fresh test, this unchanged retry, or a reviewed start-over.
        let tap: KeptAttempt.Dispatch

        @MainActor var startOver: Bool { tap.startsOver }
    }

    init(id: String, draft: AutomationDraft? = nil, canSave: Bool, show: @escaping (AutomationTestPath) -> Void) {
        self.id = id
        self.draft = draft
        self.canSave = canSave
        self.show = show
        _charge = State(initialValue: AutomationTestCharge.at(id))
    }

    /// Starting a test is an action on the workspace, so a paused workspace or a read-only scope cannot.
    private var canRun: Bool { env.session.canAct(.manageSettings) || env.session.canAct(.useIntegrations) }
    private var metered: Bool? { env.session.aiMetered }
    private var owner: WorkspaceOwner? { env.session.workspaceOwner }

    private var inputs: AutomationTestInputs? {
        guard let subject else { return nil }
        let steps = Set(subject.actionSteps.map(\.recordID))
        return AutomationTestInputs(id: subject.id, version: subject.version, sample: sample, skipped: skipped.intersection(steps).sorted())
    }

    var body: some View {
        NavigationStack {
            Form {
                if let subject {
                    loaded(subject)
                } else if let loadIssue {
                    Section {
                        Label(loadIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                        Button("Try again", systemImage: "arrow.clockwise") { Task { await load() } }
                    }
                } else {
                    Section { ProgressView().frame(maxWidth: .infinity) }
                }
            }
            .navigationTitle("Test run")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog(askTitle, isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                                titleVisibility: .visible, presenting: asked) { ask in
                Button(ask.startOver ? "Run a new test" : "Run test") { confirm(ask) }
                Button("Cancel", role: .cancel) {}
            } message: { ask in
                Text(askMessage(ask))
            }
            .confirmationDialog("Start fresh?", isPresented: Binding(get: { reconcilingKey != nil }, set: { if !$0 { reconcilingKey = nil } }),
                                titleVisibility: .visible, presenting: reconcilingKey) { key in
                Button("I've checked, start fresh") { startFresh(key) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(metered == false
                     ? "Do this once you are sure about the earlier test. The next test is a new request, and AI steps in it call the model again."
                     : metered == true
                     ? "Do this once AI usage in Billing shows whether the earlier test used credits. The next test is a new request, and AI steps in it are charged again."
                     : "Do this once you are sure about the earlier test. The next test is a new request, and where this server charges for AI, AI steps in it are charged again.")
            }
            .workspaceAction(action)
            .task(id: owner) { await load() }
            .onChange(of: canRun) { if !canRun { asked = nil; reconcilingKey = nil } }
            .onChange(of: owner) {
                // Another member, workspace or sign-out: nothing read for the last one stays on screen.
                if owner != subject?.owner { asked = nil; reconcilingKey = nil; dismiss() }
            }
        }
    }

    @ViewBuilder private func loaded(_ subject: AutomationTestSubject) -> some View {
        let current = inputs
        if newer {
            Section {
                Label("This automation was saved again since the test opened. Nothing was run.", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(WTheme.warning)
                Button("Load the saved version", systemImage: "arrow.clockwise") { Task { await load() } }
            } footer: {
                if draft?.dirty == true { Text("Your unsaved changes in the builder stay as they are.") }
            }
        }
        if let draft, draft.dirty || draft.serverVersion != subject.version {
            Section {
                Label(draft.serverVersion != subject.version
                      ? "This tests the version saved most recently, which is not the one the builder opened. Your unsaved changes aren't included."
                      : "Tests run the saved version. Your unsaved changes aren't included.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.warning)
                // Saving here never turns a flow on and never replaces a teammate's version; the builder asks for both.
                if canSave, env.session.canAct(.manageSettings), draft.dirty, draft.remote == nil, draft.serverVersion == subject.version,
                   draft.blocking.isEmpty, !(draft.current.enabled && (draft.isNew || !draft.baseline.enabled)) {
                    Button("Save changes first") { saveFirst(draft) }
                }
            }
        }
        // The tap the Run button stands for, drawn against the kept attempt as it is now.
        let tap = current.flatMap { inputs in (try? inputs.encoded()).flatMap { charge.dispatch(inputs, body: $0, owner: owner) } }
        if let pendingKey = charge.pendingKey(for: owner) {
            let unknown = charge.unknown(for: owner)
            Section {
                Label(unknown
                      ? (metered == false
                         ? "An earlier test may have run its AI steps, and Warmbly can't confirm it. Running another calls the model again."
                         : "An earlier test may have run\(Self.usedCredits(metered)), and Warmbly can't confirm it. \(metered == true ? "Check AI usage in Billing" : "Check its effects") before running another.")
                      : (tap?.replays == true
                         ? "An earlier test may have run. Running it again unchanged asks for that answer under its original key while the server still remembers it."
                         : "An earlier test with other values may have run\(Self.usedCredits(metered)). Put them back to ask for its answer, or start a new test."),
                      systemImage: "questionmark.circle")
                    .foregroundStyle(WTheme.warning)
                if unknown || tap?.replays != true {
                    Button("I've checked, start fresh") { reconcilingKey = pendingKey }
                }
            }
        }
        Section {
            Text("Other actions are previewed: they aren't sent and change no records. Conditions use these values, so editing them changes the path.")
                .font(.footnote).foregroundStyle(.secondary)
            AutomationSampleFields(document: $sample)
            Button("Reset to sample event", systemImage: "arrow.counterclockwise") {
                sample = AutomationVocabulary.sample(for: subject.trigger)
                sampleTrigger = subject.trigger
            }
        } header: {
            Text("Sample event")
        } footer: {
            if sample.isEmpty { Text("Add at least one value to test with.") }
        }
        let steps = subject.actionSteps
        if !steps.isEmpty {
            let included = steps.filter { !skipped.contains($0.recordID) }.count
            Section {
                ForEach(steps, id: \.recordID) { node in
                    Toggle(subject.graph.numbered(node.recordID, trigger: subject.trigger), isOn: Binding(
                        get: { !skipped.contains(node.recordID) },
                        set: { if $0 { skipped.remove(node.recordID) } else { skipped.insert(node.recordID) } }
                    ))
                }
            } header: {
                Text("Steps to include (\(included) of \(steps.count))")
            } footer: {
                Text("A step turned off is skipped in this test. Conditions still decide which steps are reached.")
            }
        }
        let charged = subject.chargedSteps(skipping: Set(current?.skipped ?? []))
        Section {
            Button {
                requestRun(subject, current, tap)
            } label: {
                Label(tap?.replays == true ? "Get the earlier answer" : "Run test", systemImage: "play.fill")
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .disabled(action.busy || !canRun || sample.isEmpty || newer)
        } footer: {
            if !canRun {
                Text("Your role can't run tests in this workspace.")
            } else if !charged.isEmpty {
                Text("If the test reaches them, \(charged.count == 1 ? "1 AI step calls" : "\(charged.count) AI steps call") the model for real" + (metered == false ? "." : metered == nil ? ", and where this server charges for AI, \(charged.count == 1 ? "it is" : "they are") charged to the workspace's AI balance." : " and \(charged.count == 1 ? "is" : "are") charged to the workspace's AI balance."))
            }
        }
        result(subject, current)
    }

    @ViewBuilder private func result(_ subject: AutomationTestSubject, _ current: AutomationTestInputs?) -> some View {
        if let answer = charge.answer(for: owner), answer.inputs.id == subject.id {
            if answer.inputs == current, answer.subject.version == subject.version {
                Section {
                    if answer.trace.isEmpty { Text("No steps were reached from the trigger.").foregroundStyle(.secondary) }
                    ForEach(Array(answer.trace.enumerated()), id: \.offset) { _, row in
                        AutomationNodeResultRow(result: row, graph: answer.subject.graph, trigger: answer.subject.trigger, test: true)
                    }
                    if !answer.trace.isEmpty {
                        Button("Show the path on the flow", systemImage: "point.3.connected.trianglepath.dotted") {
                            var map: [String: String] = [:]
                            for row in answer.trace { map[row.text("node_id")] = row.text("status") }
                            show(AutomationTestPath(statuses: map, graph: answer.subject.graph))
                        }
                    }
                } header: {
                    Text("Result")
                } footer: {
                    if answer.trace.contains(where: { $0.text("status") != "skipped" && Self.callsModel($0, in: answer.subject.graph) }) {
                        Text(metered == false ? "AI steps listed above may have called the model. Steps not listed weren't reached." : "AI steps listed above may have called the model and used credits. Steps not listed weren't reached.")
                    } else if !answer.trace.isEmpty {
                        Text("Steps not listed weren't reached.")
                    }
                }
            } else {
                Section {
                    Text("The sample, the steps included or the saved version changed since the last result, so it's hidden. Run the test again to see the path for these values.")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text("Result")
                }
            }
        }
    }

    /// A trace row for an AI condition or an AI action of the graph that was tested.
    private static func callsModel(_ row: WorkspaceDocument, in graph: AutomationGraph) -> Bool {
        if row.text("type") == "action" { return AutomationVocabulary.isAI(row.text("action")) }
        return row.text("type") == "condition" && graph.node(row.text("node_id"))?.object("condition").text("field") == "ai"
    }

    /// Credits are claimed only where AI is metered, hedged when unknown and left out when it isn't.
    private static func usedCredits(_ metered: Bool?) -> String {
        switch metered {
        case true?: " and used credits"
        case nil: " and, where this server charges for AI, used credits"
        case false?: ""
        }
    }

    private var askTitle: String {
        guard let asked else { return "" }
        return asked.charged.isEmpty ? "Run a new test?" : "Run AI steps for real?"
    }

    private func askMessage(_ ask: AutomationTestRun.Ask) -> String {
        var parts: [String] = []
        if ask.startOver { parts.append("An earlier test may already have run\(Self.usedCredits(metered)). This starts a new one.") }
        if !ask.charged.isEmpty {
            let names = ask.charged.map { ask.subject.graph.numbered($0, trigger: ask.subject.trigger) }
            parts.append("If the test reaches them, these call the model: \(names.joined(separator: ", ")). Other actions are only previewed.")
            parts.append(WorkspaceAICost.confirm(metered, "each AI step reached is charged to the workspace's AI balance."))
        }
        parts.append("It runs the saved version with the sample and steps shown.")
        return parts.joined(separator: " ")
    }

    // MARK: Loading

    /// Reads the saved automation for the member and workspace on screen; an older read landing late is dropped.
    private func load() async {
        loads += 1
        let mine = loads
        guard let owner else {
            subject = nil
            loadIssue = "No workspace is open."
            return
        }
        let api = env.api
        let path = "automations/\(id)"
        let identity = await api.identity
        do {
            let page: WorkspaceValue = try await WorkspaceContext.$identity.withValue(identity) { () async throws -> WorkspaceValue in
                try await WorkspaceContext.$owner.withValue(owner) { () async throws -> WorkspaceValue in try await api.get(path) }
            }
            guard mine == loads, self.owner == owner else { return }
            guard let fresh = AutomationTestSubject(page.record.object("automation"), id: id, owner: owner, identity: identity) else {
                throw WorkspaceIssue("This automation couldn't be read, so it can't be tested.")
            }
            adopt(fresh)
        } catch {
            guard mine == loads else { return }
            if subject?.owner != owner { subject = nil }
            loadIssue = error.localizedDescription
        }
    }

    private func adopt(_ fresh: AutomationTestSubject) {
        subject = fresh
        loadIssue = nil
        newer = false
        if sample.isEmpty || sampleTrigger != fresh.trigger {
            sample = AutomationVocabulary.sample(for: fresh.trigger)
            sampleTrigger = fresh.trigger
        }
        skipped.formIntersection(fresh.actionSteps.map(\.recordID))
        // The builder shows a newer save as its own notice when it has edits, and adopts it when it has none.
        if let draft, draft.serverVersion != fresh.version {
            let api = env.api
            Task { await WorkspaceContext.$owner.withValue(fresh.owner) { _ = await draft.refresh(api) } }
        }
    }

    // MARK: Running

    /// Acts on the tap the rendered button stood for, with the subject and inputs it was drawn with.
    private func requestRun(_ shown: AutomationTestSubject, _ shownInputs: AutomationTestInputs?, _ tap: KeptAttempt.Dispatch?) {
        guard canRun, !sample.isEmpty, let shownInputs, let tap, let body = try? shownInputs.encoded(), tap.body == body,
              shown == subject, shownInputs == inputs else { return }
        let ask = Ask(subject: shown, inputs: shownInputs, body: body,
                      charged: tap.replays ? [] : shown.chargedSteps(skipping: Set(shownInputs.skipped)), tap: tap)
        // An unchanged retry asks for the first attempt's answer under its key, which the member already confirmed.
        if tap.replays || (ask.charged.isEmpty && !ask.startOver) { send(ask) } else { asked = ask }
    }

    private func confirm(_ ask: Ask) {
        asked = nil
        // The values on screen must still be the ones confirmed.
        guard ask.inputs == inputs, ask.subject == subject else {
            action.error = "The test changed while you were deciding, so nothing was run. Review it and run it again."
            return
        }
        send(ask)
    }

    /// The member checked the attempt this confirmation named; a newer or settled one is left alone.
    private func startFresh(_ key: String) {
        reconcilingKey = nil
        guard canRun, let subject, subject.owner == owner, charge.reconcile(key, owner: owner) else {
            action.error = "That test was already settled or replaced on another screen, so nothing changed here. Review it again."
            return
        }
    }

    private func send(_ ask: Ask) {
        let api = env.api
        let session = env.session
        let consent = env.aiConsent
        let charge = charge
        action.run({
            try verify(ask.subject, session: session)
            // A test that reaches an AI step sends the sample to the AI services.
            if !ask.subject.chargedSteps(skipping: Set(ask.inputs.skipped)).isEmpty { try await consent.require() }
            do {
                _ = try await charge.send(api, ask.subject, ask.inputs, tap: ask.tap) {
                    // An older server ignores expected_updated_at, so the saved version is read once more right before.
                    let page: WorkspaceValue = try await api.get("automations/\(ask.subject.id)")
                    let flow = page.record.object("automation")
                    guard flow.recordID == ask.subject.id else { throw WorkspaceIssue("This automation no longer exists, so nothing was run.") }
                    guard flow.text("updated_at") == ask.subject.version else { throw AutomationTestError.changed }
                    // Skipped steps must still be action steps of the saved version.
                    let steps = Set(AutomationGraph(flow.object("graph")).order)
                    guard ask.inputs.skipped.allSatisfy(steps.contains) else { throw AutomationTestError.changed }
                    try verify(ask.subject, session: session)
                }
            } catch AutomationTestError.changed {
                newer = true
                throw AutomationTestError.changed
            }
        }, in: ask.subject.owner.orgID, announce: false)
    }

    /// The test still belongs to the member, workspace, server and sign-in it was read for, and they may still run it.
    private func verify(_ subject: AutomationTestSubject, session: SessionStore) throws {
        guard session.workspaceOwner == subject.owner, WorkspaceContext.owner == subject.owner,
              APIClient.originKey() == subject.origin else { throw RequestScopeError.workspaceChanged }
        if let identity = WorkspaceContext.identity, identity != subject.identity {
            throw WorkspaceIssue("You signed in again since the test opened, so nothing was run. Close the test and open it again.")
        }
        guard session.canAct(.manageSettings) || session.canAct(.useIntegrations) else {
            throw WorkspaceIssue("Your role can no longer run tests in this workspace.")
        }
    }

    private func saveFirst(_ draft: AutomationDraft) {
        let api = env.api
        let consent = env.aiConsent
        let session = env.session
        action.run({
            guard session.canAct(.manageSettings) else { throw WorkspaceIssue("Your role can no longer edit automations.") }
            guard !(draft.current.enabled && (draft.isNew || !draft.baseline.enabled)) else {
                throw WorkspaceIssue("Saving would turn this automation on. Save it from the builder, which asks first.")
            }
            try await draft.requireAI(consent)
            try await draft.save(api)
            await load()
        }, in: env.session.currentOrgID)
    }
}

// MARK: - Run history

struct AutomationRunHistory: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    let graph: AutomationGraph
    let trigger: String
    @State private var filter = "all"

    var body: some View {
        WorkspaceScreen("Run history", .init("automations/\(id)/runs", query: ["limit": "100"], key: "runs"), header: {
            Section {
                Picker("Show", selection: $filter) {
                    Text("All").tag("all")
                    Text("Failed").tag("error")
                    Text("Succeeded").tag("success")
                    Text("Running").tag("running")
                }
                .pickerStyle(.segmented)
            }
        }) { page, load in
            Section { AutomationRunMetrics(runs: page.rows) }
            let rows = page.rows.filter { filter == "all" || $0.text("status") == filter }
            Section {
                WorkspaceRows(rows, empty: page.rows.isEmpty ? "No runs yet. Runs appear here when the trigger fires." : "No runs match.") { run in
                    NavigationLink {
                        AutomationRunDetail(run: run, graph: graph, trigger: trigger)
                    } label: {
                        runRow(run)
                    }
                }
            } footer: {
                if !page.rows.isEmpty { Text("The latest \(page.rows.count) runs.") }
            }
            .onChange(of: env.realtime.pulse(for: .automations)) { load.reload() }
        }
    }

    private func runRow(_ run: WorkspaceDocument) -> some View {
        let status = run.text("status")
        let failed = run.rows("node_results").first { $0.text("status") == "error" }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                StatusPill(text: AutomationRunFormat.statusLabel(status), tone: AutomationRunFormat.statusTone(status))
                Spacer()
                if let date = AutomationRunFormat.date(run.text("started_at")) {
                    Text(date, format: .relative(presentation: .named)).font(.footnote).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                Text("\(run.rows("node_results").count) steps").font(.footnote).foregroundStyle(.secondary)
                if let seconds = AutomationRunFormat.duration(run) {
                    Text("· " + AutomationRunFormat.durationText(seconds)).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let failed {
                Text(failed.text("error", run.text("error_detail"))).font(.footnote).foregroundStyle(WTheme.negative).lineLimit(2)
            } else if !run.text("error_detail").isEmpty {
                Text(run.text("error_detail")).font(.footnote).foregroundStyle(WTheme.negative).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Totals over the runs loaded: how often the flow ran, how often it failed, and how long it takes.
struct AutomationRunMetrics: View {
    let runs: [WorkspaceDocument]

    var body: some View {
        let finished = runs.filter { $0.text("status") != "running" }
        let failures = runs.filter { $0.text("status") == "error" }.count
        let rate = finished.isEmpty ? nil : Double(finished.count - failures) / Double(finished.count)
        let durations = runs.compactMap(AutomationRunFormat.duration).sorted()
        let median = durations.isEmpty ? nil : durations[durations.count / 2]
        let last = runs.compactMap { AutomationRunFormat.date($0.text("started_at")) }.max()
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
            GridRow {
                metric("Runs", "\(runs.count)")
                metric("Success", rate.map { "\(Int(($0 * 100).rounded()))%" } ?? "—")
            }
            GridRow {
                metric("Failed", "\(failures)", tone: failures > 0 ? .rose : nil)
                metric("Typical time", median.map(AutomationRunFormat.durationText) ?? "—")
            }
        }
        .padding(.vertical, 4)
        if let last {
            LabeledContent("Last run") { Text(last, format: .relative(presentation: .named)) }
        }
    }

    private func metric(_ title: String, _ value: String, tone: Tone? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold).monospacedDigit()).foregroundStyle(tone?.color ?? WTheme.ink)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct AutomationRunDetail: View {
    let run: WorkspaceDocument
    let graph: AutomationGraph
    let trigger: String

    var body: some View {
        List {
            Section {
                LabeledContent("Status") {
                    StatusPill(text: AutomationRunFormat.statusLabel(run.text("status")), tone: AutomationRunFormat.statusTone(run.text("status")))
                }
                LabeledContent("Trigger", value: AutomationVocabulary.triggerLabel(run.text("trigger_event")))
                if let start = AutomationRunFormat.date(run.text("started_at")) {
                    LabeledContent("Started") { Text(start, format: .dateTime.month().day().hour().minute().second()) }
                }
                if let seconds = AutomationRunFormat.duration(run) {
                    LabeledContent("Took", value: AutomationRunFormat.durationText(seconds))
                }
                if !run.text("error_detail").isEmpty {
                    Text(run.text("error_detail")).foregroundStyle(WTheme.negative).textSelection(.enabled)
                }
            }
            Section("Steps") {
                let results = run.rows("node_results")
                if results.isEmpty { Text("No steps ran.").foregroundStyle(.secondary) }
                ForEach(Array(results.enumerated()), id: \.offset) { _, row in
                    AutomationNodeResultRow(result: row, graph: graph, trigger: trigger)
                }
            }
        }
        .navigationTitle("Run")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Sample event fields

/// Edits a sample event's values in place, nested objects included, keeping each value's type.
struct AutomationSampleFields: View {
    @Binding var document: WorkspaceDocument
    @State private var newKey = ""

    init(document: Binding<WorkspaceDocument>) {
        _document = document
    }

    var body: some View {
        ForEach(document.keys.sorted(), id: \.self) { key in
            row(key)
                .swipeActions {
                    Button("Remove", role: .destructive) { document[key] = nil }
                }
        }
        HStack {
            TextField("Add a field", text: $newKey).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Add") {
                let key = newKey.trimmedField
                guard !key.isEmpty, document[key] == nil else { return }
                document[key] = .string("")
                newKey = ""
            }
            .frame(minWidth: 44, minHeight: 44)
            .disabled(newKey.trimmedField.isEmpty || document[newKey.trimmedField] != nil)
        }
    }

    @ViewBuilder private func row(_ key: String) -> some View {
        let value = document[key] ?? .null
        switch value {
        case .bool:
            Toggle(key, isOn: Binding(get: { document.flag(key) }, set: { document[key] = .bool($0) }))
        case .number:
            LabeledContent(key) {
                TextField(key, value: Binding<Decimal?>(get: { if case .number(let n) = document[key] { return n }; return nil },
                                                        set: { document[key] = $0.map(WorkspaceValue.number) ?? .null }), format: .number)
                    .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
            }
        case .array(let items):
            if items.allSatisfy({ if case .string = $0 { return true }; return false }) {
                LabeledContent(key) {
                    TextField("Comma separated", text: Binding(get: { document.strings(key).joined(separator: ", ") }, set: {
                        document[key] = .strings($0.split(separator: ",").map { String($0).trimmedField }.filter { !$0.isEmpty })
                    }))
                    .multilineTextAlignment(.trailing).textInputAutocapitalization(.never)
                }
            } else {
                // Lists of objects or numbers are sent as they are; a comma field would flatten them.
                LabeledContent(key, value: "\(items.count) items kept")
            }
        case .object:
            NavigationLink {
                Form {
                    AutomationSampleFields(document: Binding(get: { document[key]?.record ?? [:] }, set: { document[key] = .object($0) }))
                }
                .navigationTitle(key)
                .navigationBarTitleDisplayMode(.inline)
            } label: {
                LabeledContent(key, value: "\(value.record.count) fields")
            }
        default:
            LabeledContent(key) {
                TextField(key, text: Binding(get: { document.text(key) }, set: { document[key] = .string($0) }))
                    .multilineTextAlignment(.trailing).textInputAutocapitalization(.never).autocorrectionDisabled()
            }
        }
    }
}

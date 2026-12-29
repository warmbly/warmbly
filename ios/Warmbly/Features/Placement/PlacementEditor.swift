import Foundation
import SwiftUI

/// A saved campaign email step to test, and the version the opening screen showed.
struct PlacementPrefill: Equatable {
    let campaignID: String
    let stepID: String
    var savedAt: Date?
}

/// Starts a placement test or batch, confirming copy count and maximum cost before anything sends or spends.
struct PlacementEditor: View {
    @Environment(AppEnvironment.self) private var env
    let overview: WorkspaceDocument
    let batch: Bool
    /// The step this was opened for; never swapped for another step or campaign when it can't be tested.
    var prefill: PlacementPrefill?

    @State private var draft: WorkspaceDocument
    @State private var scope = "mailboxes"
    @State private var source = "custom"
    @State private var seeds: [WorkspaceDocument]?
    @State private var steps: [WorkspaceDocument] = []
    @State private var textOnly = false
    @State private var quote: Placement.BatchQuote?
    /// The exact request the shown quote answered; a batch starts with these fields and no others.
    @State private var quotedFor: WorkspaceDocument?
    /// The sign-in, member, workspace, role and server the quote, its error and the receipt belong to.
    @State private var readScope = ""
    @State private var quoteError: String?
    @State private var quoting = false
    /// Only the newest preview may land; an older answer arriving late is dropped.
    @State private var quoteGeneration = 0
    /// The amount the member agreed to pay; consent to one amount never covers another.
    @State private var consented: Decimal?
    @State private var started: [WorkspaceDocument]?
    /// The scope the shown receipt was started in; it shows in no other.
    @State private var startedFor: String?
    @State private var prefillIssue: String?

    private var purpose: PlacementStarts.Purpose { batch ? .batch : .single }

    /// The unsettled start kept for this member, workspace, server and purpose, if any.
    private var starts: PlacementStarts? { PlacementStarts.peek(env.session.workspaceOwner, purpose) }

    /// Why starting is not allowed right now, checked again under the one-start flag.
    private var startDenied: String? {
        if env.session.restricted { return "Placement tests aren't available with restricted access." }
        if !env.session.workspaceWritable { return "This workspace is paused by the partner that manages it, so tests can't start." }
        if !env.session.canAct(.sendCampaigns) { return "Starting a placement test needs permission to send campaigns." }
        if !env.session.can(.viewAnalytics) { return "Placement tests need permission to view analytics." }
        return nil
    }

    init(overview: WorkspaceDocument, batch: Bool, prefill: PlacementPrefill? = nil) {
        self.overview = overview
        self.batch = batch
        self.prefill = prefill
        let first = overview.rows("panels").first { $0.flag("available") }
        var initial: WorkspaceDocument = [
            "panel": .string(first?.text("panel") ?? "instance"), "pace": .string("spaced"), "tracking": .string("off"),
            "sample": .object(["mode": .string("all")]), "on_unavailable": .string("defer"),
            "sender_scope": .object([:])
        ]
        if let prefill {
            initial["campaign_id"] = .string(prefill.campaignID)
            initial["sequence_id"] = .string(prefill.stepID)
        }
        _draft = State(initialValue: initial)
        _source = State(initialValue: prefill == nil ? "custom" : "step")
        // Nothing starts on the opened step until its saved version was read back.
        _prefillIssue = State(initialValue: prefill == nil ? nil : Self.checking)
    }

    private static let checking = "Checking the step you opened this from…"

    /// The opened step is still the chosen one, so its check applies.
    private var prefillChosen: Bool {
        guard let prefill, source == "step" else { return false }
        return draft.text("campaign_id") == prefill.campaignID && draft.text("sequence_id") == prefill.stepID
    }

    private var panelKey: String { draft.text("panel") }
    private var panel: WorkspaceDocument { overview.rows("panels").first { $0.text("panel") == panelKey } ?? [:] }
    /// The overview's allowance; nil when unreadable, which never reads as free.
    private var allowance: Placement.Allowance? { Placement.allowance(overview.object("usage")) }
    private var scopeKey: String { PlacementOverviewScope.key(env.session) }
    private var compare: Bool { draft.text("tracking") == "compare" }
    private var senderID: String { draft.text("sender_account_id") }
    private var senderEmail: String { seeds?.first { $0.text("email_account_id") == senderID }?.text("email") ?? "" }

    /// Mailboxes that can send a test: connected and not seeds themselves.
    private var senders: [WorkspaceDocument] { (seeds ?? []).filter { $0.text("status") == "active" && !$0.flag("seed") } }

    /// Own seed inboxes this sender can reach: connected, on another domain.
    private var reachableSeeds: [WorkspaceDocument] {
        (seeds ?? []).filter { seed in
            seed.flag("seed") && seed.text("status") == "active"
                && (batch || senderEmail.isEmpty || domain(seed.text("email")) != domain(senderEmail))
        }
    }

    private var chosenSeeds: [String] {
        guard panelKey == "workspace" else { return [] }
        let reachable = Set(reachableSeeds.map { $0.text("email_account_id") })
        return draft.strings("seed_ids").filter(reachable.contains)
    }

    private var chosenFamilies: [String] {
        guard panelKey != "workspace" else { return [] }
        let offered = Set(panel.rows("families").map { $0.text("family") })
        return draft.strings("families").filter(offered.contains)
    }

    private var copyFields: WorkspaceDocument {
        var fields: WorkspaceDocument = [:]
        if !draft.text("contact_id").isEmpty { fields["contact_id"] = draft["contact_id"] }
        if source == "step" {
            fields["campaign_id"] = draft["campaign_id"]
            fields["sequence_id"] = draft["sequence_id"]
        } else {
            fields["subject"] = .string(draft.text("subject").trimmedField)
            fields["body_plain"] = .string(draft.text("body_plain"))
            fields["body_html"] = .string(draft.text("body_html"))
        }
        return fields
    }

    /// The request without the agreed spend.
    private var payload: WorkspaceDocument {
        var fields = copyFields
        fields["tracking"] = draft["tracking"]
        fields["panel"] = draft["panel"]
        if !chosenSeeds.isEmpty { fields["seed_ids"] = .strings(chosenSeeds) }
        if !chosenFamilies.isEmpty { fields["families"] = .strings(chosenFamilies) }
        if batch {
            var sample = draft.object("sample")
            if sample.text("mode") == "all" { sample = ["mode": .string("all")] }
            fields["sample"] = .object(sample)
            fields["on_unavailable"] = draft["on_unavailable"]
            if scope == "mailboxes" {
                fields["sender_account_ids"] = draft["sender_account_ids"]
            } else {
                var filter = draft.object("sender_scope").filter { !$0.value.text.isEmpty || !$0.value.items.isEmpty }
                filter["type"] = .string(scope)
                if scope != "campaign" { filter["campaign_id"] = nil }
                fields["sender_scope"] = .object(filter)
            }
        } else {
            fields["sender_account_id"] = draft["sender_account_id"]
            if draft.text("pace") == "quick" { fields["pace"] = .string("quick") }
        }
        return fields
    }

    /// Only the instance panel charges the workspace balance; Cloud counts its own allowance when it opens the test.
    private var singleCost: Placement.Cost {
        guard panelKey == "instance", let allowance else { return Placement.Cost() }
        return Placement.cost(allowance, tests: compare ? 2 : 1)
    }

    /// Why the form cannot start yet, shown instead of a silently disabled button.
    private var issue: String? {
        if batch {
            if scope == "mailboxes" && draft.strings("sender_account_ids").isEmpty { return "Choose the mailboxes to test." }
            if scope == "campaign" && draft.object("sender_scope").text("campaign_id").isEmpty { return "Choose the campaign whose senders to test." }
        } else if senderID.isEmpty {
            return seeds != nil && senders.isEmpty ? "Connect a mailbox first. Seed inboxes cannot send a test." : "Choose the mailbox to send from."
        }
        if source == "step" {
            if prefillChosen, let prefillIssue { return prefillIssue }
            if draft.text("campaign_id").isEmpty { return "Choose a campaign." }
            if draft.text("sequence_id").isEmpty { return steps.isEmpty ? "This campaign has no email step to test." : "Choose a step." }
        } else {
            if draft.text("subject").trimmedField.isEmpty { return "Write a subject." }
            if draft.text("body_plain").trimmedField.isEmpty && draft.text("body_html").trimmedField.isEmpty { return "Write the email body." }
            // The server's own bounds (config.SequenceSubjectLimit and SequenceBodyLimit, in bytes times four).
            if draft.text("subject").utf8.count > 400 { return "The subject is too long for a test." }
            if draft.text("body_plain").utf8.count + draft.text("body_html").utf8.count > 120_000 {
                return "The message is too long for a test. Shorten the body or its plain-text version."
            }
        }
        guard panel.flag("available") else { return panel.text("reason", "Choose a panel that can run a test.") }
        if panel.int("seeds") == 0 {
            return panelKey == "workspace" ? "You have no seed inboxes yet. Mark one under Seed inboxes." : "This panel has no seed inboxes yet."
        }
        if panelKey == "workspace" && !draft.strings("seed_ids").isEmpty && chosenSeeds.isEmpty {
            return "None of the seed inboxes you chose can take a test from this sender. Choose others, or clear the choice."
        }
        if !batch {
            if panelKey == "instance" && allowance == nil { return "This workspace's test allowance couldn't be read. Go back and open the test again." }
            let cost = singleCost
            if let refusal = cost.refusal { return refusal }
            if cost.paid > 0 && consented != cost.usd { return "Agree to use up to \(Placement.money(cost.usd)) of the workspace balance to start." }
        }
        return nil
    }

    var body: some View {
        Form {
            if let started, let startedFor, !startedFor.isEmpty, startedFor == scopeKey {
                startedSection(started)
            } else if let starts, let attempt = starts.unresolved {
                // The form stays locked: an edited or new request must not go out while this one may have started.
                unresolvedSection(starts, attempt)
            } else {
                senderSection
                messageSection
                recipientSection
                if batch { batchQuoteSection } else { singleStartSection }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(batch ? "Test many senders" : "Test a sender")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadSeeds() }
        .task(id: source + "|" + draft.text("campaign_id")) { await loadSteps() }
        .onChange(of: payload) {
            // Another request: the quote, the agreed amount and any unsent attempt were for the old one.
            clearQuote()
        }
        .onChange(of: singleCost) { consented = nil }
        .onChange(of: scopeKey) {
            // Another sign-in, member, role or server: no price, consent, error or receipt carries over.
            clearQuote()
            started = nil
            startedFor = nil
        }
        .onChange(of: env.session.currentOrgID) {
            // A draft names another workspace's mailboxes and campaigns; nothing carries over.
            started = nil
            startedFor = nil
            clearQuote()
            seeds = nil
            draft["sender_account_id"] = nil
            draft["sender_account_ids"] = nil
            draft["campaign_id"] = nil
            draft["seed_ids"] = nil
            Task { await loadSeeds() }
        }
        .onChange(of: textOnly) {
            if textOnly && ["on", "compare"].contains(draft.text("tracking")) { draft["tracking"] = .string("campaign") }
        }
    }

    // MARK: Sections

    @ViewBuilder private var senderSection: some View {
        Section {
            if batch {
                Picker("Senders", selection: $scope) {
                    Text("Chosen mailboxes").tag("mailboxes")
                    Text("A campaign's senders").tag("campaign")
                    Text("Whole workspace").tag("workspace")
                }
                batchScopeFields
            } else if seeds != nil {
                Picker("Send from", selection: $draft.string("sender_account_id")) {
                    Text("Choose").tag("")
                    ForEach(senders.map { ($0.text("email_account_id"), $0.text("email")) }, id: \.0) { id, email in Text(email).tag(id) }
                }
                .onChange(of: senderID) { draft["seed_ids"] = nil }
            } else {
                WorkspaceSelection(title: "Send from", source: .mailboxes, selected: $draft.singleID("sender_account_id"))
            }
        } header: {
            Text(batch ? "Senders" : "Sender")
        } footer: {
            if !batch { Text("Seed inboxes are left out: a seed cannot send a test.") }
        }
    }

    @ViewBuilder private var batchScopeFields: some View {
        if scope == "mailboxes" {
            WorkspaceSelection(title: "Mailboxes", source: .mailboxes, multiple: true, selected: $draft.strings("sender_account_ids"))
        } else {
            let filter = $draft.object("sender_scope")
            if scope == "campaign" {
                WorkspaceSelection(title: "Campaign", source: .campaigns, selected: filter.singleID("campaign_id"))
            }
            DisclosureGroup("Narrow the senders") {
                WorkspaceFields(data: filter, fields: [
                    .init("providers", "Mailbox providers", .strings), .init("domains", "Sending domains", .strings),
                    .init("tag_ids", "Tags", .many(.tags)), .init("include_inactive", "Include disconnected mailboxes", .toggle),
                    .init("untested_days", "Only mailboxes untested for (days)", .number)
                ])
            }
        }
        let sample = $draft.object("sample")
        Picker("Sample", selection: sample.string("mode", default: "all")) {
            Text("Every sender").tag("all")
            Text("A random number").tag("random")
            Text("A percentage").tag("percent")
            Text("A number per domain").tag("per_domain")
            Text("A number per provider").tag("per_provider")
        }
        let mode = sample.wrappedValue.text("mode", "all")
        if mode != "all" {
            WorkspaceFields(data: sample, fields: [mode == "percent" ? .init("percent", "Percent", .number) : .init("count", "How many", .number)])
        }
        if ["random", "percent"].contains(mode) {
            Picker("Spread across", selection: sample.string("stratify")) {
                Text("Any").tag("")
                Text("Providers").tag("provider")
                Text("Domains").tag("domain")
            }
        }
        Picker("If a sender cannot send now", selection: $draft.string("on_unavailable")) {
            Text("Retry later").tag("defer")
            Text("Skip it").tag("skip")
        }
    }

    @ViewBuilder private var messageSection: some View {
        Section {
            Picker("Copy", selection: $source) {
                Text("Write it here").tag("custom")
                Text("A campaign step").tag("step")
            }
            .pickerStyle(.segmented)
            .onChange(of: source) {
                if source == "custom" && draft.text("tracking") == "campaign" { draft["tracking"] = .string("off") }
                if source == "custom" { textOnly = false }
            }
            if source == "custom" {
                WorkspaceFields(data: $draft, fields: [.init("subject", "Subject", required: true)])
                // body_html and body_plain are what POST placement/tests and placement/batches take.
                NativeEmailEditor(plain: $draft.string("body_plain"), html: $draft.string("body_html"), title: "Body",
                                  placeholder: "Write the email to test",
                                  toPlain: { EmailPlainText.outreach(html: $0) },
                                  // The same writer the web test form offers, under the gate /generation applies.
                                  ai: env.session.canAct(.manageCampaigns) && env.session.can(.useAI) ? EmailEditorAI() : nil)
            } else {
                WorkspaceSelection(title: "Campaign", source: .campaigns, selected: $draft.singleID("campaign_id"))
                    .onChange(of: draft.text("campaign_id")) { draft["sequence_id"] = nil }
                if !draft.text("campaign_id").isEmpty {
                    Picker("Step", selection: $draft.string("sequence_id")) {
                        Text("Choose").tag("")
                        ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                            Text(step.firstText(["subject", "name"], fallback: "Step \(index + 1)")).tag(step.recordID)
                        }
                    }
                    WorkspaceSelection(title: "Personalize for", source: .contacts, selected: $draft.singleID("contact_id"))
                }
            }
        } header: {
            Text("Message")
        } footer: {
            if source == "custom" {
                Text("Seed inboxes get the formatted body with its plain-text version. The plain text follows the body unless you edit it separately in the editor; a plain-only message sends no HTML.")
            }
        }
    }

    @ViewBuilder private var recipientSection: some View {
        Section {
            let panels = overview.rows("panels")
            Picker("Panel", selection: $draft.string("panel")) {
                ForEach(Array(panels.enumerated()), id: \.offset) { _, row in
                    Text(Placement.panel(row.text("panel")) + (row.flag("available") ? "" : " (unavailable)")).tag(row.text("panel"))
                }
            }
            .onChange(of: panelKey) { draft["families"] = nil; draft["seed_ids"] = nil }
            if panelKey == "workspace" {
                if seeds == nil {
                    Text("Every seed inbox the sender can reach gets a copy.").font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                } else {
                    WorkspaceChecks(title: "Only these seed inboxes", options: reachableSeeds.map { ($0.text("email_account_id"), $0.text("email")) },
                                    selected: $draft.strings("seed_ids"))
                }
            } else if !panel.rows("families").isEmpty {
                WorkspaceChecks(title: "Only these providers", options: panel.rows("families").map {
                    ($0.text("family"), "\($0.text("label", $0.text("family"))) · \($0.int("seeds"))")
                }, selected: $draft.strings("families"))
            }
            Picker("Tracking", selection: $draft.string("tracking")) {
                if source == "step" { Text("As the campaign").tag("campaign") }
                if !textOnly { Text("On").tag("on") }
                Text("Off").tag("off")
                if !textOnly { Text("Compare with and without").tag("compare") }
            }
            if !batch {
                Picker("Delivery", selection: $draft.string("pace")) {
                    Text("Spaced").tag("spaced")
                    Text("Quick").tag("quick")
                }
            }
        } header: {
            Text("Seed inboxes")
        } footer: {
            Text(recipientFooter)
        }
    }

    private var recipientFooter: String {
        var lines = [panel.flag("available") ? Placement.panelHint[panelKey] ?? "" : panel.text("reason")]
        if textOnly { lines.append("This campaign sends plain text, which carries no tracking.") }
        if compare { lines.append("A comparison sends two tests, one tracked and one not, and counts as two.") }
        if !batch && draft.text("pace") == "quick" {
            lines.append("Quick sends a copy every \(min(overview.int("spacing_seconds", 60), Placement.quickSpacingSeconds)) seconds, which some providers treat as a burst.")
        }
        return lines.filter { !$0.isEmpty }.joined(separator: " ")
    }

    @ViewBuilder private var singleStartSection: some View {
        let cost = singleCost
        let tests = compare ? 2 : 1
        let perTest = estimatedSeeds
        Section {
            LabeledContent("Tests", value: "\(tests)")
            if perTest > 0 { LabeledContent("Copies sent", value: "up to \(perTest * tests)") }
            if panelKey == "instance", let allowance, let limit = allowance.limit, let free = allowance.free {
                LabeledContent("Free tests left this month", value: "\(free) of \(limit)")
                LabeledContent("Free tests after this", value: "\(max(0, free - tests))")
            }
            LabeledContent("Cost", value: singleCostLabel(cost))
            if cost.paid > 0, let balance = allowance?.balance {
                LabeledContent("Workspace balance", value: Placement.money(balance))
            }
            if cost.paid > 0 && cost.refusal == nil {
                Toggle("Use up to \(Placement.money(cost.usd)) of the workspace balance", isOn: consent(to: cost.usd))
            }
            if let issue { Text(issue).font(.subheadline).foregroundStyle(WTheme.warning) }
            if let detail = starts?.detail, !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(WTheme.negative) }
            // Frozen as shown: the confirmed start sends these bytes and nothing the form changes into.
            let usd: Decimal? = cost.paid > 0 && cost.refusal == nil ? cost.usd : nil
            let fields = Self.withSpend(payload, usd)
            let request = Self.request("placement/tests", fields, copies: perTest * tests, usd: usd, tests: tests, sender: senderID)
            let dispatch = PlacementStarts.Dispatch(.fresh(revision: starts?.revision ?? 0))
            let access = env.session.shellIdentity
            let shownScope = scopeKey
            WorkspaceButton(compare ? "Start comparison" : "Start test", symbol: "paperplane",
                            confirmation: startConfirmation(copies: perTest * tests, usd: usd)) {
                try await start(request, dispatch, access: access, scope: shownScope) {
                    guard issue == nil, Self.withSpend(payload, singleCost.paid > 0 ? singleCost.usd : nil) == fields,
                          usd == nil || consented == usd else { throw WorkspaceIssue("The form changed. Check it and start again.") }
                }
            }
            .disabled(issue != nil || request == nil || shownScope.isEmpty)
        } header: {
            Text("Start")
        } footer: {
            if cost.paid > 0 && cost.refusal == nil {
                Text(Self.spendNote)
            } else if panelKey == "cloud" {
                Text("Warmbly Cloud counts this against the linked Cloud workspace's own tests and checks them when the test opens.")
            }
        }
    }

    /// Precise about where the money comes from; this screen can't change billing.
    private static let spendNote = "This month's free tests are used up. Starting uses at most this amount of the workspace's existing balance. If automatic reload is already turned on in billing, it may top the balance up as usual; nothing here changes billing."

    private func singleCostLabel(_ cost: Placement.Cost) -> String {
        if cost.paid > 0 {
            return cost.refusal == nil ? "\(Placement.money(cost.usd)) for \(cost.paid) paid \(cost.paid == 1 ? "test" : "tests")" : "Can't be paid here"
        }
        switch panelKey {
        case "cloud": return "Counted by Warmbly Cloud"
        case "instance":
            guard let allowance else { return "Unknown" }
            return allowance.limit == nil ? "Not counted" : "Free"
        default: return "Free"
        }
    }

    /// Drops the quote, its error and the agreed amount, and lets no older preview land.
    private func clearQuote() {
        quote = nil
        quotedFor = nil
        readScope = ""
        quoteGeneration += 1
        quoting = false
        quoteError = nil
        consented = nil
    }

    /// A toggle that agrees to exactly `usd`; a later amount reads as not agreed.
    private func consent(to usd: Decimal) -> Binding<Bool> {
        Binding(get: { consented == usd }, set: { consented = $0 ? usd : nil })
    }

    /// Seeds one test sends to: the chosen ones, else up to the instance's cap.
    private var estimatedSeeds: Int {
        if !chosenSeeds.isEmpty { return chosenSeeds.count }
        let families = panel.rows("families").filter { chosenFamilies.contains($0.text("family")) }
        let available = families.isEmpty ? panel.int("seeds") : families.reduce(0) { $0 + $1.int("seeds") }
        let cap = overview.int("seeds_per_test")
        return cap > 0 ? min(available, cap) : available
    }

    @ViewBuilder private var batchQuoteSection: some View {
        let shownScope = scopeKey
        let current = readScope == shownScope && !shownScope.isEmpty
        Section {
            if let issue {
                Text(issue).font(.subheadline).foregroundStyle(WTheme.warning)
            } else {
                Button {
                    Task { await requestQuote() }
                } label: {
                    HStack {
                        Label(quote == nil || !current ? "Check senders and cost" : "Check again", systemImage: "list.bullet.clipboard")
                        if quoting { Spacer(); ProgressView() }
                    }
                }
                .disabled(quoting || shownScope.isEmpty)
            }
            if current, let quoteError { Text(quoteError).font(.subheadline).foregroundStyle(WTheme.negative) }
            if current, let quote { quoteRows(quote, scope: shownScope) }
        } header: {
            Text("Start")
        } footer: {
            Text("Checking sends nothing. It counts the senders a batch would use now and the most it can cost. Starting picks the senders again, so a sample or a changed workspace can use other mailboxes; it never spends more than the amount you agree to.")
        }
    }

    @ViewBuilder private func quoteRows(_ quote: Placement.BatchQuote, scope: String) -> some View {
        let cost = quote.cost
        LabeledContent("Senders matched", value: "\(quote.matched)")
        LabeledContent("Senders selected", value: "\(quote.selected)")
        if quote.inactive > 0 { LabeledContent("Not connected now", value: "\(quote.inactive)") }
        LabeledContent("Sending domains", value: "\(quote.domains)")
        ForEach(Array(quote.providers.enumerated()), id: \.offset) { _, provider in
            LabeledContent(provider.text("label", provider.text("key")), value: "\(provider.int("senders")) senders")
        }
        LabeledContent("Tests", value: "\(quote.tests)")
        LabeledContent("Copies sent", value: "up to \(quote.maxSends)")
        if quote.concurrency > 0 { LabeledContent("Senders at once", value: "\(quote.concurrency)") }
        if quote.metered {
            LabeledContent("Free tests", value: "\(quote.freeTests)")
            LabeledContent("Cost", value: cost.paid == 0 ? "Free"
                : cost.refusal == nil ? "up to \(Placement.money(cost.usd)) for \(cost.paid) paid tests" : "\(cost.paid) paid tests, can't be paid here")
        } else {
            LabeledContent("Cost", value: panelKey == "workspace" ? "Free" : "Not counted")
        }
        if quote.overMax {
            Text("This selection has \(quote.selected) senders and a batch can hold \(quote.sendersMax). Narrow the senders or take a sample.")
                .font(.subheadline).foregroundStyle(WTheme.warning)
        } else if let refusal = cost.refusal {
            Text(refusal).font(.subheadline).foregroundStyle(WTheme.warning)
        } else if cost.paid > 0 {
            if let balance = quote.balance { LabeledContent("Balance", value: Placement.money(balance)) }
            Toggle("Use up to \(Placement.money(cost.usd)) of the balance", isOn: consent(to: cost.usd))
            Text(Self.spendNote).font(.footnote).foregroundStyle(WTheme.inkSecondary)
        }
        if let detail = starts?.detail, !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(WTheme.negative) }
        // Exactly the selection the quote counted, with exactly the amount it showed.
        let asked = quotedFor
        let usd: Decimal? = cost.paid > 0 && cost.refusal == nil ? cost.usd : nil
        let request = asked.flatMap { Self.request("placement/batches", Self.withSpend($0, usd), copies: quote.maxSends, usd: usd, tests: nil, sender: nil) }
        let dispatch = PlacementStarts.Dispatch(.fresh(revision: starts?.revision ?? 0))
        let access = env.session.shellIdentity
        WorkspaceButton("Start batch", symbol: "paperplane",
                        confirmation: startConfirmation(copies: quote.maxSends, usd: usd, senders: quote.selected)) {
            try await start(request, dispatch, access: access, scope: scope) {
                guard let asked, asked == payload, quotedFor == asked, self.quote == quote, readScope == scope,
                      usd == nil || consented == usd else {
                    throw WorkspaceIssue("The form changed. Check the senders and cost again.")
                }
            }
        }
        .disabled(quote.selected < 1 || quote.maxSends < 1 || quote.overMax || cost.refusal != nil
                  || (usd != nil && consented != usd) || quotedFor != payload || request == nil)
    }

    @ViewBuilder private func startedSection(_ rows: [WorkspaceDocument]) -> some View {
        Section {
            Label(batch ? "Batch queued." : rows.count > 1 ? "Comparison started." : "Test started.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(WTheme.positive)
            if startedFor == scopeKey {
                ForEach(rows.filter { !$0.recordID.isEmpty }, id: \.recordID) { row in
                    NavigationLink {
                        if batch { PlacementBatchDetail(id: row.recordID) } else { PlacementTestDetail(id: row.recordID) }
                    } label: {
                        WorkspaceRow(row.text("subject", "Placement test"), row.text("sender_email"), value: Placement.status(row.text("status")))
                    }
                }
            }
        } footer: {
            Text("Results fill in as each seed inbox reports where the copy landed.")
        }
    }

    /// A start that may have gone through: check before anything else is sent.
    @ViewBuilder private func unresolvedSection(_ starts: PlacementStarts, _ attempt: PlacementStarts.Kept) -> some View {
        let access = env.session.shellIdentity
        let shownScope = scopeKey
        Section {
            Label(batch ? "The batch may have started" : "The test may have started", systemImage: "questionmark.circle")
                .foregroundStyle(WTheme.warning)
            if !starts.detail.isEmpty { Text(starts.detail).font(.subheadline).foregroundStyle(WTheme.inkSecondary) }
            Text(unresolvedGuidance(starts, attempt)).font(.subheadline)
            NavigationLink {
                PlacementHistory(batch: batch)
            } label: {
                WorkspaceRow(batch ? "Check recent batches" : "Check recent tests", symbol: "clock.arrow.circlepath")
            }
            if starts.replayable(access: access), startDenied == nil {
                let dispatch = PlacementStarts.Dispatch(.replay(key: attempt.key))
                WorkspaceButton(starts.processing ? "Ask how it ended" : "Send the same request again", symbol: "arrow.clockwise",
                                confirmation: "Send the same start again, with the same key? While the server still remembers the first one, it answers with that start instead of beginning another.") {
                    try await start(attempt.request, dispatch, access: access, scope: shownScope) {}
                }
            }
            let key = attempt.key
            WorkspaceButton("It didn't start: edit and try again", symbol: "square.and.pencil",
                            confirmation: "Only continue if the list shows it did not start. A new start sends mail\(attempt.request.usd == nil ? "" : " and can spend from the balance") again.") {
                // The member checked this start; one settled or replaced elsewhere is left alone.
                guard starts.reconcile(key) else { throw WorkspaceIssue("That start was already settled or replaced on another screen, so nothing changed here.") }
                consented = nil
            }
        } header: {
            Text("Check before trying again")
        }
    }

    private func unresolvedGuidance(_ starts: PlacementStarts, _ attempt: PlacementStarts.Kept) -> String {
        var text = "Warmbly couldn't confirm the outcome. It may already be sending "
        text += attempt.request.copies > 0 ? "up to \(attempt.request.copies) emails" : "email"
        if let usd = attempt.request.usd { text += " and taking up to \(Placement.money(usd)) from the workspace balance" }
        text += "."
        if starts.identityLost {
            text += " It was sent under an earlier sign-in, so Warmbly can't ask the server about it from this one."
        } else if attempt.access != env.session.shellIdentity {
            text += " Your access in this workspace changed since it was sent, so Warmbly won't send it again from here."
        } else if let denied = startDenied {
            text += " " + denied
        } else if !starts.replayable(access: env.session.shellIdentity) {
            text += SendAttempt.keyIsLive(since: attempt.issued) && starts.serverUnsure
                ? " The server can't say how it ended, so sending it again can't tell either."
                : " It was sent too long ago for the server to still answer for it, so sending it again could start another."
        } else if starts.processing {
            text += " The server was still working on it. Ask again in a moment to see how it ended."
        }
        text += " Check the list before you try again."
        return text
    }

    // MARK: Actions

    private func startConfirmation(copies: Int, usd: Decimal?, senders: Int? = nil) -> String {
        var text = "Send "
        text += copies > 0 ? "up to \(copies) real emails" : "real email"
        if let senders { text += " from \(senders) mailboxes" } else if !senderEmail.isEmpty { text += " from \(senderEmail)" }
        text += " to seed inboxes?"
        if let usd { text += " It uses up to \(Placement.money(usd)) of the workspace balance." }
        return text
    }

    /// Sorted keys, so the same fields always make the same bytes; the idempotency check hashes the exact body.
    private static func stableBody(_ fields: WorkspaceDocument) throws -> Data {
        try SendAttempt.encode(fields)
    }

    private static func withSpend(_ fields: WorkspaceDocument, _ usd: Decimal?) -> WorkspaceDocument {
        var out = fields
        if let usd { out["max_usd"] = .number(usd) }
        return out
    }

    private static func request(_ path: String, _ fields: WorkspaceDocument, copies: Int, usd: Decimal?, tests: Int?,
                                sender: String?) -> PlacementStarts.Request? {
        guard let body = try? stableBody(fields) else { return nil }
        return PlacementStarts.Request(path: path, body: body, copies: copies, usd: usd, tests: tests, sender: sender)
    }

    /// Sends the confirmed start through this scope's one record; `check` runs under its flag, after any wait.
    private func start(_ request: PlacementStarts.Request?, _ dispatch: PlacementStarts.Dispatch, access: String, scope: String,
                       check: @MainActor () throws -> Void) async throws {
        guard let request else { throw WorkspaceIssue("The form couldn't be prepared. Check it and try again.") }
        guard !scope.isEmpty, scopeKey == scope else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
        guard let key = PlacementStarts.key(WorkspaceContext.owner, purpose) else { throw RequestScopeError.workspaceUnconfirmed }
        let seedsChosen = !chosenSeeds.isEmpty
        let panel = panelKey
        let rows: [WorkspaceDocument]
        do {
            rows = try await PlacementStarts.at(key).start(env.api, request, access: access, dispatch: dispatch) {
                guard env.session.workspaceOwner == WorkspaceContext.owner, env.session.shellIdentity == access, scopeKey == scope else {
                    throw WorkspaceIssue(WorkspaceAsk<Void>.outdated)
                }
                if let denied = startDenied { throw WorkspaceIssue(denied + " Nothing was sent.") }
                try check()
            }
        } catch let failure as APIError where failure.code != "reauth_required" {
            // A refusal read under another scope is not shown as this one's.
            guard scopeKey == scope else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
            throw WorkspaceIssue(Placement.message(for: failure, panel: panel, chosenSeeds: seedsChosen))
        }
        guard env.session.workspaceOwner == WorkspaceContext.owner, scopeKey == scope else { return }
        started = rows
        startedFor = scope
        clearQuote()
    }

    private func requestQuote() async {
        let asked = payload
        let scope = scopeKey
        guard !scope.isEmpty else { return }
        // A re-check withdraws the old price and consent first; only this answer can bring them back.
        clearQuote()
        readScope = scope
        let generation = quoteGeneration
        quoting = true
        defer { if generation == quoteGeneration { quoting = false } }
        do {
            let value: WorkspaceValue = try await env.api.request(.post, "placement/batches/preview", bodyData: try Self.stableBody(asked))
            // A late answer for another sign-in, member, role, workspace or server never prices this form.
            guard generation == quoteGeneration, asked == payload, scope == scopeKey else { return }
            guard case .object(let data)? = value.record["data"], let parsed = Placement.BatchQuote(data) else {
                quoteError = "The server's answer couldn't be read, so no cost is shown and nothing can start from it. Nothing was sent. Check again."
                return
            }
            quote = parsed
            quotedFor = asked
        } catch is CancellationError {
        } catch {
            guard generation == quoteGeneration, asked == payload, scope == scopeKey else { return }
            quoteError = Placement.message(for: error, panel: panelKey, chosenSeeds: !chosenSeeds.isEmpty)
        }
    }

    private func loadSeeds() async {
        // The seed list needs VIEW_CAMPAIGNS; without it the sender comes from the mailbox picker.
        guard env.session.can(.viewCampaigns) else { return }
        let owner = env.session.workspaceOwner
        let origin = APIClient.originKey()
        guard let page = try? await WorkspaceQuery("placement/seeds").fetch(env.api), owner == env.session.workspaceOwner,
              origin == APIClient.originKey() else { return }
        seeds = page.rows
        if !batch, senderID.isEmpty, let first = senders.first {
            draft["sender_account_id"] = .string(first.text("email_account_id"))
        }
    }

    private func loadSteps() async {
        let campaign = draft.text("campaign_id")
        steps = []
        textOnly = false
        guard source == "step", !campaign.isEmpty else { return }
        if let prefill, campaign == prefill.campaignID { prefillIssue = Self.checking }
        let api = env.api
        let owner = env.session.workspaceOwner
        async let stepPage = try? WorkspaceQuery("campaigns/\(campaign)/steps").fetch(api)
        async let campaignValue: WorkspaceValue? = try? api.get("campaigns/\(campaign)")
        let (page, record) = await (stepPage, campaignValue)
        guard campaign == draft.text("campaign_id"), owner == env.session.workspaceOwner else { return }
        steps = (page?.rows ?? []).filter { $0.text("kind", "email") == "email" }
        if let prefill, campaign == prefill.campaignID {
            prefillIssue = Self.prefillIssue(prefill, page: page)
        }
        let detail = record?.record ?? [:]
        textOnly = detail.flag("text_only") || detail.object("data").flag("text_only") || detail.object("campaign").flag("text_only")
        if draft.text("sequence_id").isEmpty, let first = steps.first { draft["sequence_id"] = .string(first.recordID) }
    }

    /// Why the opened step can't be tested as it was shown; nil when it can.
    private static func prefillIssue(_ prefill: PlacementPrefill, page: WorkspacePage?) -> String? {
        guard let page else { return "This campaign's steps couldn't be read. Go back and try again." }
        guard let row = page.rows.first(where: { $0.recordID == prefill.stepID }), row.text("kind", "email") == "email" else {
            return "The step you opened this from was deleted or is no longer an email, so it can't be tested."
        }
        guard let saved = prefill.savedAt else { return nil }
        let raw = row.text("updated_at")
        let parsed = (try? Date(raw, strategy: .iso8601)) ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
        guard let parsed, abs(parsed.timeIntervalSince(saved)) < 0.002 else {
            return "This step was saved again since you opened it. Go back and reopen it, so the test is the version you've read."
        }
        return nil
    }

    private func domain(_ email: String) -> String {
        email.split(separator: "@").last.map { $0.lowercased() } ?? ""
    }
}

/// One placement test of a saved campaign step, on the same overview, gates and confirmation as Placement tests.
struct PlacementStepTestView: View {
    @Environment(AppEnvironment.self) private var env
    let prefill: PlacementPrefill
    @State private var overview: WorkspaceDocument?
    @State private var error: String?
    /// The scope the overview or its error was read under; shown in no other.
    @State private var readScope = ""
    /// The workspace it was opened in; the step belongs there and nowhere else.
    @State private var openedIn: String?

    var body: some View {
        let scope = PlacementOverviewScope.key(env.session)
        Group {
            if let reason = blocked {
                ContentUnavailableView("Can't test placement", systemImage: "lock", description: Text(reason))
            } else if let overview, !scope.isEmpty, readScope == scope {
                PlacementEditor(overview: overview, batch: false, prefill: prefill)
            } else if let error, !scope.isEmpty, readScope == scope {
                ContentUnavailableView {
                    Label("Couldn't open placement tests", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Test inbox placement")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scope) { await load() }
    }

    private var blocked: String? {
        if let openedIn, openedIn != env.session.currentOrgID { return "This step belongs to another workspace. Open it there to test it." }
        if env.session.restricted { return "Placement tests aren't available with restricted access." }
        if !env.session.workspaceWritable { return "This workspace is paused by the partner that manages it, so tests can't start." }
        if !env.session.canAct(.sendCampaigns) { return "Starting a placement test needs permission to send campaigns." }
        if !env.session.can(.viewAnalytics) { return "Placement tests need permission to view analytics." }
        return nil
    }

    private func load() async {
        if openedIn == nil { openedIn = env.session.currentOrgID }
        let scope = PlacementOverviewScope.key(env.session)
        if readScope != scope {
            overview = nil
            error = nil
        }
        guard blocked == nil, !scope.isEmpty else { return }
        do {
            let value: WorkspaceValue = try await env.api.get("placement/overview")
            guard scope == PlacementOverviewScope.key(env.session) else { return }
            // The same check the Placement tests screen applies, so an unreadable allowance never prices a test.
            guard case .object(let data)? = value.record["data"], Placement.validOverview(data) else {
                overview = nil
                error = "The placement allowance couldn't be read, so no test can be priced. Try again in a moment."
                readScope = scope
                return
            }
            overview = data
            error = nil
            readScope = scope
        } catch is CancellationError {
        } catch {
            guard scope == PlacementOverviewScope.key(env.session) else { return }
            overview = nil
            self.error = error.localizedDescription
            readScope = scope
        }
    }
}

/// An unsettled placement start kept in memory per member, workspace, server and purpose, with its bytes and Idempotency-Key.
@MainActor @Observable
final class PlacementStarts {
    enum Purpose: Hashable { case single, batch }

    struct Key: Hashable {
        let userID: String
        let orgID: String
        let origin: String
        let purpose: Purpose
    }

    /// Exactly what one start sends, frozen when the member confirmed it.
    struct Request: Equatable {
        let path: String
        let body: Data
        let copies: Int
        /// The spend the member agreed to; nil when free.
        let usd: Decimal?
        /// Tests a single start creates (two for a comparison); nil for a batch.
        let tests: Int?
        /// The single test's sender; nil for a batch.
        let sender: String?
    }

    /// The start that went out: its request, key, first send time and who sent it under which sign-in and access.
    struct Kept: Equatable {
        let request: Request
        let key: String
        let issued: Date
        let identity: Int
        let access: String
    }

    /// What the member confirmed, fixed then.
    enum Choice: Equatable {
        case fresh(revision: Int)
        case replay(key: String)
    }

    /// One confirmed start; a fresh-sign-in rerun continues only the key it first went out under.
    @MainActor
    final class Dispatch {
        let choice: Choice
        fileprivate(set) var key: String?
        init(_ choice: Choice) { self.choice = choice }

        fileprivate var required: String? {
            if let key { return key }
            if case let .replay(kept) = choice { return kept }
            return nil
        }
    }

    @MainActor @Observable
    fileprivate final class Book {
        var records: [Key: PlacementStarts] = [:]
    }

    private static let book = Book()

    static func key(_ owner: WorkspaceOwner?, _ purpose: Purpose) -> Key? {
        guard let owner else { return nil }
        return Key(userID: owner.userID, orgID: owner.orgID, origin: APIClient.originKey(), purpose: purpose)
    }

    /// The kept record for this scope; reading never creates one.
    static func peek(_ owner: WorkspaceOwner?, _ purpose: Purpose) -> PlacementStarts? {
        guard let key = key(owner, purpose) else { return nil }
        return book.records[key]
    }

    static func at(_ key: Key) -> PlacementStarts {
        // Only scopes with a start to settle stay registered.
        let idle = book.records.filter { $0.key != key && !$0.value.holds }.map(\.key)
        for gone in idle { book.records[gone] = nil }
        if let known = book.records[key] { return known }
        let made = PlacementStarts(key)
        book.records[key] = made
        return made
    }

    /// Sign-out: every kept start goes, including records an editor or call still holds.
    static func clearAll() {
        for record in book.records.values { record.retire() }
        book.records = [:]
    }

    let key: Key
    @ObservationIgnored private var ledger = SendAttempt()
    @ObservationIgnored private var kept: Kept?
    @ObservationIgnored private var retired = false
    private(set) var revision = 0
    private(set) var sending = false
    /// The kept start went out under an earlier sign-in; its key can't be asked about from this one.
    private(set) var identityLost = false
    /// What the server said last, shown only in this scope.
    private(set) var detail = ""

    private init(_ key: Key) { self.key = key }

    fileprivate var holds: Bool { sending || kept != nil }

    private func retire() {
        retired = true
        ledger.startOver()
        kept = nil
        detail = ""
        identityLost = false
        revision += 1
    }

    /// The start that may have gone through; nil when nothing may have.
    var unresolved: Kept? {
        _ = revision
        return ledger.mayHaveSent ? kept : nil
    }

    var processing: Bool {
        _ = revision
        return ledger.lastOutcome == .processing
    }

    /// The server can't say how it ended, so resending can't tell either.
    var serverUnsure: Bool {
        _ = revision
        return ledger.lastOutcome == .unknown
    }

    /// Resending the same bytes and key can still get the server's answer, for the same sign-in and access.
    func replayable(access: String) -> Bool {
        _ = revision
        guard let kept = unresolved else { return false }
        return !ledger.outcomeUnknown && !identityLost && SendAttempt.keyIsLive(since: kept.issued) && kept.access == access
    }

    /// The member checked the start with `key` themselves; false when it was settled or replaced meanwhile.
    @discardableResult
    func reconcile(_ key: String) -> Bool {
        guard !retired, !sending, ledger.mayHaveSent, kept?.key == key else { return false }
        ledger.startOver()
        kept = nil
        detail = ""
        identityLost = false
        revision += 1
        return true
    }

    /// Takes the one-start flag, runs `preflight` under it, then sends exactly `request`.
    func start(_ api: APIClient, _ request: Request, access: String, dispatch: Dispatch,
               preflight: @MainActor () async throws -> Void) async throws -> [WorkspaceDocument] {
        guard !retired else { throw RequestScopeError.signedOut }
        guard let owner = WorkspaceContext.owner, owner.userID == key.userID, owner.orgID == key.orgID,
              APIClient.originKey() == key.origin else { throw RequestScopeError.workspaceUnconfirmed }
        guard !sending else { throw WorkspaceIssue("A start is still waiting for its answer.") }
        if let registered = Self.book.records[key], registered !== self { throw PlacementStartError.stale }
        Self.book.records[key] = self
        if dispatch.key == nil {
            switch dispatch.choice {
            case let .fresh(seen):
                guard seen == revision else { throw PlacementStartError.stale }
                if ledger.mayHaveSent { throw PlacementStartError.unresolved }
            case let .replay(wanted):
                guard let kept = unresolved, kept.key == wanted, kept.request == request, replayable(access: access) else {
                    throw PlacementStartError.stale
                }
            }
        } else {
            // A fresh-sign-in rerun: only the bytes already sent under that key.
            guard let kept, kept.key == dispatch.key, kept.request == request, kept.access == access,
                  SendAttempt.keyIsLive(since: kept.issued) else { throw PlacementStartError.stale }
        }
        sending = true
        revision += 1
        defer {
            sending = false
            revision += 1
        }
        let identity: Int
        if let bound = WorkspaceContext.identity { identity = bound } else { identity = await api.identity }
        guard !retired else { throw RequestScopeError.signedOut }
        if let kept, kept.identity != identity {
            if ledger.mayHaveSent {
                identityLost = true
                throw PlacementStartError.unresolved
            }
            if dispatch.key != nil { throw PlacementStartError.stale }
            ledger.startOver()
            self.kept = nil
        }
        try await preflight()
        guard !retired else { throw RequestScopeError.signedOut }
        let prepared: SendAttempt.Prepared
        do {
            prepared = try ledger.prepare(request.path, body: request.body)
        } catch {
            throw PlacementStartError.unresolved
        }
        if let required = dispatch.required, prepared.key != required { throw PlacementStartError.stale }
        if kept?.key != prepared.key {
            kept = Kept(request: request, key: prepared.key, issued: Date(), identity: identity, access: access)
        }
        dispatch.key = prepared.key
        detail = ""
        revision += 1
        let value: WorkspaceValue
        do {
            value = try await api.request(.post, prepared.path, bodyData: prepared.body, idempotencyKey: prepared.key)
        } catch {
            if retired { throw RequestScopeError.signedOut }
            _ = ledger.failed(error)
            let reauth = (error as? APIError)?.code == "reauth_required"
            if reauth { throw error }
            if !ledger.mayHaveSent {
                // Refused: nothing started, so nothing is kept for later.
                kept = nil
                throw error
            }
            detail = error.localizedDescription
            throw PlacementStartError.unresolved
        }
        if retired { throw RequestScopeError.signedOut }
        guard let rows = Self.started(value, request) else {
            // A 2xx this build can't match to the request proves nothing; resending could start a second paid one.
            _ = ledger.failed(APIError.decoding(WorkspaceIssue("The start answer didn't match the request.")))
            detail = "The server answered, but not in a form Warmbly could match to this start."
            throw PlacementStartError.unresolved
        }
        ledger.succeeded()
        kept = nil
        identityLost = false
        return rows
    }

    /// The started rows when the answer is the right shape: the expected tests from the reviewed sender, or one batch.
    private static func started(_ value: WorkspaceValue, _ request: Request) -> [WorkspaceDocument]? {
        let isID: (String) -> Bool = { UUID(uuidString: $0) != nil }
        guard let data = value.record["data"] else { return nil }
        if let tests = request.tests {
            guard case let .array(items) = data else { return nil }
            let rows = data.records
            guard rows.count == items.count, rows.count == tests, rows.allSatisfy({ isID($0.recordID) }) else { return nil }
            if let sender = request.sender?.lowercased(), !rows.allSatisfy({ $0.text("sender_account_id").lowercased() == sender }) {
                return nil
            }
            return rows
        }
        guard case let .object(batch) = data, isID(batch.recordID) else { return nil }
        return [batch]
    }
}

enum PlacementStartError: LocalizedError, Equatable {
    /// The start may have gone through; the editor shows what to check.
    case unresolved
    /// Another screen started, settled or replaced this start since it was confirmed.
    case stale

    var errorDescription: String? {
        switch self {
        case .unresolved: "Warmbly couldn't confirm whether this started, so nothing new was sent. Check the list before trying again."
        case .stale: "This start changed on another screen since you confirmed it, so nothing was sent. Check the form and try again."
        }
    }
}

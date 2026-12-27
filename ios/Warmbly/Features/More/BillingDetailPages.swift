import SwiftUI

// Read-only billing history and reference pages: nothing charges, changes a plan or links to payment.

// MARK: - Access

/// Shows a Billing page only while its member, workspace and server keep Billing access; otherwise it clears.
struct BillingGate<Content: View>: View {
    @Environment(AppEnvironment.self) private var env
    /// Kept for the page's whole life: a parent rerender under another session must not rebind it.
    @State private var opened: BillingReadKey
    private let content: (BillingReadKey) -> Content

    init(_ session: SessionStore, @ViewBuilder content: @escaping () -> Content) {
        self.init(BillingReadKey(session)) { _ in content() }
    }

    /// Hands the page the key it opened under, so what it opens next is bound to the same one.
    init(_ session: SessionStore, @ViewBuilder content: @escaping (BillingReadKey) -> Content) {
        self.init(BillingReadKey(session), content: content)
    }

    /// Opens under a key a parent page already holds, such as the one its rows were read under.
    init(_ key: BillingReadKey, @ViewBuilder content: @escaping (BillingReadKey) -> Content) {
        _opened = State(initialValue: key)
        self.content = content
    }

    var body: some View {
        // The key carries the billing view, so an ownership, agency, partner or server change closes the page too.
        if opened.allowed, BillingReadKey(env.session) == opened {
            content(opened)
        } else {
            ContentUnavailableView(
                "Access changed",
                systemImage: "lock",
                description: Text("Billing for this workspace is no longer open to you here.")
            )
        }
    }
}

// MARK: - Balance activity

/// Balance ledger (`GET subscription/credits/transactions`), newest first by opaque cursor; `category=store` for store lines.
struct BillingActivityView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var category = Category.all
    /// Member names by user id, read once for this workspace so a line names who ran it.
    @State private var members: [String: String] = [:]

    private enum Category: String, CaseIterable, Identifiable {
        case all = "Everything"
        case store = "Mailboxes and domains"
        var id: String { rawValue }
    }

    private var query: WorkspaceQuery {
        var params = ["limit": "50"]
        if category == .store { params["category"] = "store" }
        return WorkspaceQuery("subscription/credits/transactions", query: params)
    }

    var body: some View {
        WorkspaceScreen("Balance activity", query) {
            Section {
                Picker("Show", selection: $category) {
                    ForEach(Category.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
        } content: { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: category == .store
                              ? "No mailbox or domain charges yet."
                              : "Nothing has drawn on or added to the balance yet.") { row in
                    BillingActivityRow(row: row, actor: actorName(row))
                }
            } footer: {
                Text("Amounts in US dollars. A minus is what the balance paid; a plus is money added, included usage or a refund. Tap a line for what it ran for.")
            }
        }
        .task { await loadMembers() }
        // A new screen per workspace, so one workspace's rows never stay up while another's load.
        .id(env.session.currentOrgID)
    }

    /// "You", a teammate's name, or a neutral fallback; never the raw id.
    private func actorName(_ row: WorkspaceDocument) -> String? {
        let id = row.text("actor_user_id")
        guard !id.isEmpty, id != "00000000-0000-0000-0000-000000000000" else { return nil }
        if id == env.session.user?.id { return "You" }
        if let name = members[id], !name.isEmpty { return name }
        return "A teammate"
    }

    private func loadMembers() async {
        let org = env.session.currentOrgID
        guard let read = try? await WorkspaceSource.members.query.fetchEvery(env.api),
              !Task.isCancelled, env.session.currentOrgID == org else { return }
        var names: [String: String] = [:]
        for row in read.rows where !row.text("user_id").isEmpty {
            let name = WorkspaceSource.members.name(row)
            // The source falls back to the row's id; that is not a name.
            guard name != row.recordID, name != row.text("user_id") else { continue }
            names[row.text("user_id")] = name
        }
        members = names
    }
}

private struct BillingActivityRow: View {
    let row: WorkspaceDocument
    let actor: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var expanded = false

    /// Dollars from a backend with the balance; an older ledger line carries credits (`amount`), and a missing figure is not zero.
    private var amountUSD: Double? { BillingView.number(row, "amount_usd") }
    private var amountCredits: Double? { amountUSD == nil ? BillingView.number(row, "amount") : nil }
    private var amountSign: Double { amountUSD ?? amountCredits ?? 0 }

    private var amountText: String {
        if let amountUSD { return signed(amountUSD) }
        if let amountCredits { return (amountCredits > 0 ? "+" : "") + "\(Self.whole(amountCredits).formatted()) credits" }
        return "–"
    }

    private var afterText: String? {
        if let after = BillingView.number(row, "balance_after_usd") { return "\(WFormat.usd(after, precise: true)) after" }
        if amountUSD == nil, let after = BillingView.number(row, "balance_after") { return "\(Self.whole(after).formatted()) credits after" }
        return nil
    }

    private var when: Date? { BillingView.date(row, "created_at") }
    private var context: WorkspaceDocument { row.object("context") }
    private var quantity: Int { Self.count(row, "quantity") }
    private var inputTokens: Int { Self.count(row, "input_tokens") }
    private var outputTokens: Int { Self.count(row, "output_tokens") }
    private var model: String { row.text("model_used") }
    private var agencyShare: Double? { BillingView.number(row, "agency_delta_usd").flatMap { $0 == 0 ? nil : $0 } }

    /// What ran and who ran it, in the dashboard's order (`describeContext` in BalanceActivity.tsx).
    private var contextLines: [(label: String, value: String)] {
        var lines: [(String, String)] = []
        if let campaign = Self.named(context, "campaign_name", "campaign_id", kind: "Campaign") { lines.append(("Campaign", campaign)) }
        let contact = context.text("contact_email").trimmingCharacters(in: .whitespacesAndNewlines)
        if !contact.isEmpty { lines.append(("Contact", contact)) }
        if let automation = Self.named(context, "automation_name", "automation_id", kind: "Automation") { lines.append(("Automation", automation)) }
        let thread = context.text("thread_id")
        if !thread.isEmpty { lines.append(("Conversation", "Thread \(thread.prefix(8))")) }
        if !context.text("session_id").isEmpty { lines.append(("Remie", "A Remie session")) }
        let detail = context.text("detail").trimmingCharacters(in: .whitespacesAndNewlines)
        if !detail.isEmpty { lines.append(("Detail", detail)) }
        if let actor { lines.append(("By", actor)) }
        return lines
    }

    private var hasDetails: Bool {
        when != nil || !contextLines.isEmpty || quantity > 1 || !model.isEmpty || inputTokens > 0 || outputTokens > 0
            || afterText != nil || agencyShare != nil
    }

    var body: some View {
        if hasDetails {
            DisclosureGroup(isExpanded: $expanded) {
                details
            } label: {
                summary
            }
            .accessibilityHint(expanded ? "Hides the details" : "Shows when, what it ran for and the tokens")
        } else {
            summary
        }
    }

    // MARK: Collapsed

    private var summary: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 3) {
                Text(BillingReason.label(row.text("reason")))
                    .font(.body.weight(.medium))
                    .foregroundStyle(WTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if !summaryLine.isEmpty {
                    Text(summaryLine)
                        .font(.subheadline)
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(expanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
            VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 3) {
                Text(amountText)
                    .font(.body.weight(.medium).monospacedDigit())
                    .foregroundStyle(amountSign > 0 ? WTheme.positive : WTheme.ink)
                    .accessibilityLabel(amountText == "–" ? "Amount not reported" : amountText)
                if let afterText {
                    Text(afterText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(WTheme.inkTertiary)
                }
            }
            .layoutPriority(1)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    /// Short date, the first thing it ran for, the count and the token total.
    private var summaryLine: String {
        var parts: [String] = []
        if let when { parts.append(when.formatted(.dateTime.month(.abbreviated).day().hour().minute())) }
        if let first = contextLines.first, first.label != "By" { parts.append(first.value) }
        if quantity > 1 { parts.append("×\(quantity.formatted())") }
        let (tokens, overflow) = inputTokens.addingReportingOverflow(outputTokens)
        if !overflow, tokens > 0 { parts.append("\(WFormat.compact(tokens)) tokens") }
        return parts.joined(separator: " · ")
    }

    // MARK: Expanded

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let when { DetailLine("When", when.formatted(date: .long, time: .shortened)) }
            ForEach(Array(contextLines.enumerated()), id: \.offset) { _, line in DetailLine(line.label, line.value) }
            if quantity > 1 { DetailLine("Quantity", quantity.formatted()) }
            if !model.isEmpty { DetailLine("Model", model) }
            if inputTokens > 0 || outputTokens > 0 {
                DetailLine("Input tokens", inputTokens.formatted())
                DetailLine("Output tokens", outputTokens.formatted())
            }
            DetailLine("Amount", amountText == "–" ? "Not reported" : amountText)
            if let afterText { DetailLine("Balance", afterText) }
            if let agencyShare {
                DetailLine("Agency", agencyShare < 0
                           ? "\(WFormat.usd(-agencyShare, precise: true)) paid by the agency"
                           : "\(WFormat.usd(agencyShare, precise: true)) back to the agency")
            }
        }
        .padding(.vertical, 4)
    }

    private func signed(_ value: Double) -> String {
        let text = WFormat.usd(value, precise: true)
        return value > 0 && !text.hasPrefix("+") ? "+" + text : text
    }

    /// A name, else a short form of the id, else nothing.
    private static func named(_ context: WorkspaceDocument, _ nameKey: String, _ idKey: String, kind: String) -> String? {
        let name = context.text(nameKey).trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return "“\(name)”" }
        let id = context.text(idKey)
        return id.isEmpty ? nil : "\(kind) \(id.prefix(8))"
    }

    /// A non-negative whole count; a missing, fractional or out-of-range figure reads as zero.
    private static func count(_ row: WorkspaceDocument, _ key: String) -> Int {
        guard case let .number(value)? = row[key], value > 0 else { return 0 }
        let rounded = NSDecimalNumber(decimal: value).doubleValue.rounded(.down)
        return rounded < Double(Int.max) ? Int(rounded) : 0
    }

    /// Credits rounded without trapping on a figure outside Int.
    private static func whole(_ value: Double) -> Int {
        let rounded = value.rounded()
        guard rounded.isFinite, rounded > Double(Int.min), rounded < Double(Int.max) else { return 0 }
        return Int(rounded)
    }
}

/// A label over or beside its value, whichever fits at the current text size.
private struct DetailLine: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(label).foregroundStyle(WTheme.inkSecondary)
                Spacer(minLength: 8)
                Text(value).foregroundStyle(WTheme.ink).multilineTextAlignment(.trailing)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(WTheme.inkSecondary)
                Text(value).foregroundStyle(WTheme.ink).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

/// Plain names for ledger reason codes (`balanceModel.ts`); store lines already read as sentences.
enum BillingReason {
    private static let labels: [String: String] = [
        "writing_assistant": "Writing assistant",
        "writing_edit": "Selection edit",
        "agent_iteration": "Remie",
        "reply_draft": "Reply draft",
        "compose_draft": "Compose draft",
        "research_run": "Contact research",
        "automation_ai": "Automation AI step",
        "automation_ai_agent": "Automation AI agent",
        "automation_ai_search": "Automation AI web search",
        "campaign_ai": "Campaign switch",
        "campaign_ai_agent": "Campaign switch agent",
        "campaign_ai_search": "Campaign switch web search",
        "campaign_ai_var_search": "AI variable web search",
        "inbox_agent_draft": "Inbox agent",
        "spam_analysis": "Spam analysis",
        "placement_test": "Placement test",
        "ai_variable": "AI variable",
        "advisor_fix": "Advisor fix",
        "advisor_agent_fix": "Advisor fix",
        "lead_search": "Lead search",
        "lead_web_search": "Lead web search",
        "lead_enrich": "Lead enrichment",
        "lead_person_email": "Lead email lookup",
        "balance_top_up": "Money added",
        "credit_topup": "Money added",
        "auto_reload": "Automatic reload",
        "credit_auto_topup": "Automatic reload",
        "store_card_charge": "Card charge for the store",
        "monthly_reset": "Monthly included usage",
        "agency_transfer": "Added by your agency",
        "agency_ai_topup_refund": "Agency top-up refund",
        "trial_grant": "Trial balance",
        "tester_grant": "Test balance",
    ]

    static func label(_ key: String) -> String {
        if let label = labels[key] { return label }
        guard !key.isEmpty else { return "Balance change" }
        // A sentence written by the store, not a code.
        if key.contains(" ") || key.contains(where: \.isUppercase) { return key }
        for suffix in ["_refund", "_release"] where key.hasSuffix(suffix) {
            let base = String(key.dropLast(suffix.count))
            if let label = labels[base] { return "\(label) refund" }
        }
        let words = key.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

// MARK: - Invoices

/// The newest 24 Stripe invoices (`GET subscription/balance/invoices`), drafts and voids excluded; one page only.
struct BillingInvoicesView: View {
    @Environment(AppEnvironment.self) private var env
    /// The key the list opened under; its gate shows it only while the session still matches.
    let key: BillingReadKey

    var body: some View {
        if key.context.showsInvoices {
            list
        } else {
            // An agency client: its invoices are the agency’s.
            ContentUnavailableView("Invoices are the agency’s", systemImage: "building.2", description: Text("The agency that manages this workspace keeps its plan and invoices."))
        }
    }

    private var list: some View {
        WorkspaceScreen("Invoices", WorkspaceQuery("subscription/balance/invoices")) { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "No invoices yet.") { row in
                    let invoice = BillingInvoice(row)
                    NavigationLink {
                        // Bound to the list's key, not the session at tap time, so a row read under one key never opens under another.
                        BillingGate(key) { key in BillingInvoiceDetailView(invoice: invoice, key: key) }
                    } label: {
                        invoiceRow(invoice)
                    }
                }
            } footer: {
                Text(page.rows.count >= 24
                     ? "The newest 24 invoices. Older ones are kept with the payment provider."
                     : "Invoices for the plan, money added and automatic reloads.")
            }
        }
    }

    private func invoiceRow(_ invoice: BillingInvoice) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(invoice.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(WTheme.ink)
                Text([invoice.dateText, invoice.kindLabel].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(WTheme.inkSecondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Text(invoice.amount)
                    .font(.body.weight(.medium).monospacedDigit())
                    .foregroundStyle(WTheme.ink)
                if let status = invoice.statusLabel {
                    StatusPill(text: status.text, tone: status.tone)
                }
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Spend limits

/// AI spend limits, low-balance notice and added-money use (`GET subscription/credits/settings`), shown read-only.
struct BillingSpendLimitsView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        WorkspaceScreen("Spend limits", WorkspaceQuery("subscription/credits/settings")) { page, _ in
            let s = page.root
            Section {
                limitRow("A day", s, "spend_limit_daily_usd")
                limitRow("A week", s, "spend_limit_weekly_usd")
                limitRow("A month", s, "spend_limit_monthly_usd")
            } header: {
                Text("Workspace AI spend")
            } footer: {
                Text("Limits run per calendar day, ISO week (Monday to Sunday) and calendar month, in UTC.")
            }
            Section("Each member's AI spend") {
                limitRow("A day", s, "member_limit_daily_usd")
                limitRow("A week", s, "member_limit_weekly_usd")
                limitRow("A month", s, "member_limit_monthly_usd")
            }
            Section {
                LabeledContent("AI after included usage", value: s["ai_overage_enabled"] == nil ? "Not reported" : s.flag("ai_overage_enabled") ? "Uses added money" : "Stops")
                if s.flag("ai_overage_enabled") {
                    limitRow("Most a month", s, "ai_overage_monthly_limit_usd")
                }
                if let low = BillingView.number(s, "low_balance_usd"), low > 0 {
                    LabeledContent("Low balance notice", value: "Below \(WFormat.usd(low))")
                }
            }
        }
        .id(env.session.currentOrgID)
    }

    /// A null limit is none set; a key the server did not send (an older backend) is not reported.
    private func limitRow(_ title: String, _ settings: WorkspaceDocument, _ key: String) -> some View {
        let value: String = if let amount = BillingView.number(settings, key) {
            WFormat.usd(amount)
        } else {
            settings[key] == nil ? "Not reported" : "No limit"
        }
        return LabeledContent(title, value: value)
    }
}

// MARK: - Limits and features

/// Enforced plan limits (with approved overrides), realtime limits and enabled paid features.
struct BillingLimitsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var limits: OrgUsageSnapshot?
    @State private var rates: MoreSubscriptionLimits?
    @State private var features: WorkspaceDocument?
    @State private var loaded = false
    @State private var issue: String?
    /// Advanced by every load, so a late answer to an older one lands nowhere.
    @State private var generation = 0

    var body: some View {
        List {
            if let issue, limits == nil {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await load() } }
                }
            }
            if let limits {
                Section {
                    let read = limits.limits != nil
                    limitRow("Mailboxes", limits.mailboxes?.allowance ?? limits.limits?.maxEmailAccounts, read: read || limits.mailboxes != nil)
                    limitRow("Emails a day", limits.limits?.dailyCampaignLimit, read: read)
                    limitRow("Active campaigns", limits.limits?.maxActiveCampaigns, read: read)
                    limitRow("Contacts", limits.limits?.maxContacts, read: read)
                    limitRow("Members", limits.limits?.maxTeamMembers, read: read)
                    if let storage = limits.storage?.limitBytes, storage > 0 {
                        LabeledContent("Attachment storage", value: ByteCountFormatter.string(fromByteCount: storage, countStyle: .file))
                    }
                } header: {
                    Text("Workspace limits")
                } footer: {
                    Text("Includes any increase support approved for this workspace.")
                }
            }
            if let features {
                Section("Features") {
                    featureRow("Campaign sending", features.flag("can_send_campaigns"))
                    featureRow("Warmup", features.flag("can_use_warmup"))
                    featureRow("Unibox", features.flag("can_use_unibox"))
                    let status = features.object("subscription")
                    if status.int("daily_email_limit") > 0 {
                        LabeledContent("Daily sending cap", value: status.int("daily_email_limit").formatted())
                    }
                }
            }
            if let rates = rates?.rateLimits {
                Section {
                    rateRow("Live connections", rates.maxConnections, unit: nil)
                    rateRow("Live messages", rates.wsMessagePerMin, unit: "a minute")
                    rateRow("Live events", rates.wsEventPerMin, unit: "a minute")
                    rateRow("Channel joins", rates.wsJoinPerMin, unit: "a minute")
                } header: {
                    Text("Realtime")
                } footer: {
                    Text("How much live traffic each member's devices may use at once.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if !loaded { ProgressView() } }
        .navigationTitle("Limits and features")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: env.session.currentOrgID) { await load() }
        .refreshable { await load() }
        .onChange(of: env.realtime.pulse(for: .billing)) { Task { await load() } }
    }

    /// An absent key in a limits object the server sent is unmetered; no object at all is not reported.
    private func limitRow(_ title: String, _ value: Int?, read: Bool) -> some View {
        LabeledContent(title, value: value.map { $0.formatted() } ?? (read ? "No limit" : "Not reported"))
    }

    private func rateRow(_ title: String, _ value: Int?, unit: String?) -> some View {
        LabeledContent(title, value: value.map { "\($0.formatted())\(unit.map { " \($0)" } ?? "")" } ?? "–")
    }

    private func featureRow(_ title: String, _ on: Bool) -> some View {
        LabeledContent(title) {
            Label(on ? "Included" : "Not included", systemImage: on ? "checkmark.circle.fill" : "minus.circle")
                .foregroundStyle(on ? WTheme.positive : WTheme.inkTertiary)
        }
    }

    private func load() async {
        generation += 1
        let request = generation
        let org = env.session.currentOrgID
        async let lim: OrgUsageSnapshot = env.api.get("organization/current/limits")
        async let rate: MoreSubscriptionLimits? = try? env.api.get("subscription/limits")
        async let feat: WorkspaceValue? = try? env.api.get("subscription/features")
        do {
            let value = try await lim
            let (rateValue, featureValue) = await (rate, feat)
            guard request == generation, org == env.session.currentOrgID else { return }
            limits = value
            rates = rateValue
            features = featureValue?.record
            issue = nil
        } catch {
            guard request == generation, org == env.session.currentOrgID else { return }
            // A refusal takes down what an earlier answer showed.
            if case let .server(status, _)? = error as? APIError, status == 403 || status == 404 {
                limits = nil
                rates = nil
                features = nil
            }
            issue = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
        loaded = true
    }
}

// MARK: - Plans

/// Public plans and this workspace's private offers, for reference only; nothing starts a checkout.
struct BillingPlansView: View {
    @Environment(AppEnvironment.self) private var env
    let currentPlanID: String?
    @State private var plans: [MorePlan] = []
    @State private var offers: [WorkspaceDocument] = []
    @State private var loaded = false
    @State private var issue: String?
    @State private var generation = 0

    var body: some View {
        List {
            if let issue, plans.isEmpty {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await load() } }
                }
            }
            if !offers.isEmpty {
                Section {
                    ForEach(Array(offers.enumerated()), id: \.offset) { _, offer in
                        offerRow(offer)
                    }
                } header: {
                    Text("Offered to this workspace")
                } footer: {
                    Text("Plans Warmbly set aside for this workspace.")
                }
            }
            if loaded, plans.isEmpty, issue == nil {
                Text("This instance lists no plans.").foregroundStyle(.secondary)
            }
            ForEach(Array(plans.enumerated()), id: \.offset) { index, plan in
                Section {
                    planHeader(plan)
                    if let emails = plan.dailyEmails, emails > 0 { LabeledContent("Emails a day", value: emails.formatted()) }
                    if let mailboxes = plan.accountLimit, mailboxes > 0 { LabeledContent("Mailboxes", value: mailboxes.formatted()) }
                    if let contacts = plan.maxContacts {
                        LabeledContent("Contacts", value: contacts > 0 ? contacts.formatted() : "No cap")
                    }
                    if let allowance = plan.monthlyAllowanceUSD, allowance > 0 {
                        LabeledContent("AI included", value: "\(BillingView.dollars(allowance)) a month")
                    } else if let credits = plan.monthlyCredits, credits > 0 {
                        LabeledContent("AI credits", value: "\(credits.formatted()) a month")
                    }
                    if let workers = plan.dedicatedWorkers, workers > 0 {
                        LabeledContent("Isolated sending", value: "Included")
                    }
                } footer: {
                    if index == plans.count - 1 {
                        Text("What each plan includes as listed. The limits this workspace is held to, with any approved increase, are under Limits and features.")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if !loaded { ProgressView() } }
        .navigationTitle("Plans")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: env.session.currentOrgID) { await load() }
        .refreshable { await load() }
    }

    private func planHeader(_ plan: MorePlan) -> some View {
        let current = plan.id != nil && plan.id == currentPlanID
        let price = plan.price ?? 0
        let charged = plan.discountedPrice.flatMap { $0 > 0 && $0 < price ? $0 : nil } ?? price
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(BillingView.planTitle(plan.name))
                    .font(.headline)
                    .foregroundStyle(WTheme.ink)
                Text(priceLine(plan, price: price, charged: charged))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(WTheme.inkSecondary)
            }
            Spacer()
            if current { StatusPill(text: "Current plan", tone: .emerald) }
        }
        .accessibilityElement(children: .combine)
    }

    /// The listed price, and the yearly price when the catalogue returns one for a monthly plan.
    private func priceLine(_ plan: MorePlan, price: Double, charged: Double) -> String {
        guard price > 0 else { return "Free" }
        let listed = "\(BillingView.dollars(charged)) \(plan.duration == "year" ? "a year" : "a month")"
        guard plan.duration != "year", let yearly = plan.priceYearly, yearly > 0 else { return listed }
        return "\(listed) or \(BillingView.dollars(yearly)) a year"
    }

    /// One `customerPlanOffer`: name, monthly and yearly price in dollars, when it lapses.
    private func offerRow(_ offer: WorkspaceDocument) -> some View {
        var prices: [String] = []
        if offer.flag("monthly_available"), let monthly = BillingView.number(offer, "monthly_usd") {
            prices.append("\(BillingView.dollars(monthly)) a month")
        }
        if offer.flag("yearly_available"), let yearly = BillingView.number(offer, "yearly_usd"), yearly > 0 {
            prices.append("\(BillingView.dollars(yearly)) a year")
        }
        var detail = prices.joined(separator: " or ")
        if let expires = BillingView.date(offer, "expires_at") {
            detail += (detail.isEmpty ? "" : " · ") + "Until \(expires.formatted(.dateTime.month(.abbreviated).day().year()))"
        }
        if !offer.flag("available") {
            detail += (detail.isEmpty ? "" : " · ") + "Not available on this instance"
        }
        return VStack(alignment: .leading, spacing: 3) {
            Text(BillingView.planTitle(offer.text("name", "Offered plan")))
                .font(.body.weight(.medium))
                .foregroundStyle(WTheme.ink)
            if !detail.isEmpty {
                Text(detail)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(WTheme.inkSecondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        generation += 1
        let request = generation
        let org = env.session.currentOrgID
        do {
            async let offered: WorkspaceValue? = try? env.api.get("subscription/offers")
            let response: PlansResponse = try await env.api.get("plans")
            let offerRows = await offered?.record.rows("offers") ?? []
            guard request == generation, org == env.session.currentOrgID else { return }
            plans = (response.plans ?? []).filter { $0.isPublic != false || $0.id == currentPlanID }
                .sorted { ($0.price ?? 0) < ($1.price ?? 0) }
            offers = offerRows
            issue = nil
        } catch {
            guard request == generation, org == env.session.currentOrgID else { return }
            if case let .server(status, _)? = error as? APIError, status == 403 || status == 404 {
                plans = []
                offers = []
            }
            issue = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
        loaded = true
    }
}

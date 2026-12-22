import SwiftUI

/// Independent agency reads bound to the store's scope; refusals drop a value, transient failures keep it marked stale.
@MainActor @Observable
private final class AgencyReads {
    private(set) var values: [String: WorkspaceDocument] = [:]
    private(set) var failures: [String: String] = [:]
    /// Values on screen whose latest read failed transiently.
    private(set) var stale: Set<String> = []
    private(set) var loaded = false
    private var scope: AgencyStore.Scope?
    private var generation = 0

    func load(_ api: APIClient, _ session: SessionStore, store: AgencyStore, _ paths: [String: String]) async {
        let scope = store.scope
        guard let context = scope.context, context.shown(session) else {
            reset()
            return
        }
        if self.scope != scope { reset() }
        self.scope = scope
        generation += 1
        let request = generation
        let results: [(String, WorkspaceDocument?, Error?)]
        do {
            results = try await context.bound(session) {
                await withTaskGroup(of: (String, WorkspaceDocument?, (any Error)?).self) { group in
                    for (key, path) in paths {
                        group.addTask {
                            do {
                                let value: WorkspaceValue = try await api.get(path)
                                return (key, value.record, nil)
                            } catch {
                                return (key, nil, error)
                            }
                        }
                    }
                    var collected: [(String, WorkspaceDocument?, (any Error)?)] = []
                    for await result in group { collected.append(result) }
                    return collected
                }
            }
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            reset()
            failures = ["scope": error.localizedDescription]
            loaded = true
            return
        }
        guard !Task.isCancelled, request == generation, store.scope == scope, context.shown(session) else { return }
        var failures: [String: String] = [:]
        // A key no longer asked for (a role that lost access to it) leaves with its value.
        for key in values.keys where paths[key] == nil { values[key] = nil }
        stale = stale.intersection(paths.keys)
        for (key, doc, failure) in results {
            if let doc {
                values[key] = doc
                stale.remove(key)
            }
            if let failure {
                failures[key] = failure.localizedDescription
                if MigrationStore.transient(failure), values[key] != nil {
                    stale.insert(key)
                } else {
                    values[key] = nil
                    stale.remove(key)
                }
            }
        }
        self.failures = failures
        loaded = true
    }

    func reset() {
        generation += 1
        values = [:]
        failures = [:]
        stale = []
        loaded = false
        scope = nil
    }

    subscript(_ key: String) -> WorkspaceDocument { values[key] ?? [:] }
}

/// The shared send pool and AI balance this period, per client. Read only.
struct AgencyUsageView: View {
    @Environment(AppEnvironment.self) private var env
    let store: AgencyStore
    @State private var reads = AgencyReads()

    var body: some View {
        let usage = reads["usage"]
        let ai = reads["ai"]
        List {
            failures
            if !usage.isEmpty {
                Section {
                    if usage.flag("unlimited") {
                        LabeledContent("Send pool", value: "Unlimited")
                        LabeledContent("Used", value: AgencyFormat.sends(usage.int64("used")))
                    } else {
                        let total = max(usage.int64("total"), 1)
                        ProgressView(value: Double(min(usage.int64("used"), total)), total: Double(total)) {
                            Text("\(AgencyFormat.sends(usage.int64("used"))) of \(AgencyFormat.sends(usage.int64("total"))) sends")
                        }
                        .tint(usage.int64("remaining") * 10 < total ? WTheme.negative : WTheme.accentDeep)
                        LabeledContent("Plan pool", value: AgencyFormat.sends(usage.int64("pool_size")))
                        if usage.int64("topups") > 0 {
                            LabeledContent("Extra sends bought", value: AgencyFormat.sends(usage.int64("topups")))
                        }
                        LabeledContent("Remaining", value: AgencyFormat.sends(usage.int64("remaining")))
                        LabeledContent("Projected by period end", value: AgencyFormat.sends(usage.int64("projected")))
                    }
                    LabeledContent("Period", value: "\(AgencyFormat.date(usage.text("period_start"))) to \(AgencyFormat.date(usage.text("period_end")))")
                    LabeledContent("Days left", value: "\(usage.int("days_left"))")
                } header: {
                    Text("Shared send pool")
                } footer: {
                    Text("Every client's campaign sends draw from one pool each period.")
                }
                let clients = usage.rows("clients")
                if !clients.isEmpty {
                    Section("By client") {
                        ForEach(clients, id: \.agencyOrgID) { client in
                            let cap = client.agencyHas("monthly_send_limit")
                            WorkspaceRow(client.text("name", "Client"),
                                         cap ? "Cap \(AgencyFormat.sends(client.int64("monthly_send_limit")))" : "No cap",
                                         value: AgencyFormat.sends(client.int64("used")))
                        }
                    }
                }
            }
            if !ai.isEmpty {
                Section {
                    if ai.flag("unmetered") {
                        LabeledContent("AI", value: "Not charged on this instance")
                    } else {
                        LabeledContent("Balance", value: AgencyFormat.usd(ai, "balance_usd"))
                        LabeledContent("Plan allowance", value: AgencyFormat.usd(ai, "allowance_usd"))
                        LabeledContent("Allowance left", value: AgencyFormat.usd(ai, "allowance_left_usd"))
                        LabeledContent("Bought this period", value: AgencyFormat.usd(ai, "bought_this_period_usd"))
                        LabeledContent("Spent this period", value: AgencyFormat.usd(ai, "spent_usd"))
                        if (ai.double("moved_usd") ?? 0) > 0 {
                            LabeledContent("Moved to clients", value: AgencyFormat.usd(ai.double("moved_usd") ?? 0))
                        }
                    }
                } header: {
                    Text("AI balance")
                } footer: {
                    Text("Adding to or moving the AI balance is not available in the app.")
                }
                let clients = ai.rows("clients")
                if !ai.flag("unmetered"), !clients.isEmpty {
                    Section("AI by client") {
                        ForEach(clients, id: \.agencyOrgID) { client in
                            WorkspaceRow(client.text("name", "Client"),
                                         client.double("monthly_ai_limit_usd").map { "Cap \(AgencyFormat.usd($0))" } ?? "No cap",
                                         value: AgencyFormat.usd(client, "spent_usd"))
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if !reads.loaded { ProgressView() } }
        .navigationTitle("Usage")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: store.scope) { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder private var failures: some View {
        if store.agency.isEmpty, store.loaded {
            Section {
                Label(store.issue ?? "This agency couldn\u{2019}t be read for your account.", systemImage: "lock")
                    .foregroundStyle(WTheme.negative)
            }
        } else if !reads.failures.isEmpty {
            Section {
                ForEach(reads.failures.sorted(by: { $0.key < $1.key }), id: \.key) { item in
                    let stale = reads.stale.contains(item.key)
                    Label(stale ? "Couldn\u{2019}t refresh, so this is as last loaded. \(item.value)" : item.value,
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(stale ? WTheme.warning : WTheme.negative)
                }
                Button("Try again") { Task { await load() } }
            }
        }
    }

    private func load() async {
        await reads.load(env.api, env.session, store: store, ["usage": store.base + "/usage", "ai": store.base + "/ai-balance"])
    }
}

/// The agency's plan, period, available plans and automatic top-ups. Nothing here buys, changes or cancels anything.
struct AgencyBillingView: View {
    @Environment(AppEnvironment.self) private var env
    let store: AgencyStore
    @State private var reads = AgencyReads()

    var body: some View {
        let agency = store.agency
        let plan = agency.object("plan")
        let status = AgencyFormat.status(agency.text("status"))
        List {
            Section {
                Label("Billing is read only in the app. The plan, extra sends, the AI balance, automatic top-ups and the saved card are shown as they stand. The agency's owner or an admin manages them.",
                      systemImage: "lock")
                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            }
            if !store.billingEnabled {
                Section {
                    Text("This instance does not bill agencies.").foregroundStyle(.secondary)
                }
            }
            Section("Plan") {
                LabeledContent("Plan", value: plan.text("name", "None"))
                LabeledContent("Status") { Text(status.0).foregroundStyle(status.1) }
                if !agency.text("billing_interval").isEmpty {
                    LabeledContent("Billed", value: agency.text("billing_interval") == "year" ? "Yearly" : "Monthly")
                }
                if !agency.text("current_period_end").isEmpty {
                    LabeledContent(agency.flag("cancel_at_period_end") ? "Ends" : "Renews",
                                   value: AgencyFormat.date(agency.text("current_period_end")))
                }
                let grant = agency.object("granted")
                if !grant.isEmpty {
                    LabeledContent("Granted by Warmbly", value: grant.text("until").isEmpty ? "No end date" : "Until \(AgencyFormat.date(grant.text("until")))")
                } else if store.billingEnabled, agency.agencyHas("has_billing") {
                    // Whether Stripe holds a billing account for the agency; read only, nothing here opens it.
                    LabeledContent("Billing account", value: agency.flag("has_billing") ? "Set up with the payment provider" : "None yet")
                }
                if !plan.isEmpty {
                    planDetails(plan)
                }
            }
            topup
            aiTopup
            // An instance that bills no agencies has no plan catalogue to compare: every feature is on and the pool has no cap.
            let plans = store.billingEnabled && reads["plans"].flag("billing_enabled") ? reads["plans"].rows("data") : []
            if !plans.isEmpty {
                Section {
                    ForEach(plans, id: \.recordID) { p in
                        let current = p.recordID == agency.text("plan_id")
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(p.text("name", "Plan")).font(.body.weight(.medium))
                                if current {
                                    Text(currentLabel(agency)).font(.caption.weight(.semibold)).foregroundStyle(WTheme.accentDeep)
                                }
                            }
                            Text(priceLine(p)).font(.subheadline.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
                            planDetails(p)
                        }
                        .padding(.vertical, 4)
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Agency plans")
                } footer: {
                    Text("Listed prices in US dollars, for reference. A yearly price is charged once a year.")
                }
            }
            if !reads.failures.isEmpty {
                Section {
                    Text(reads.stale.isEmpty
                         ? "Some billing details could not be loaded."
                         : "Some billing details couldn\u{2019}t be refreshed and may be out of date.")
                        .foregroundStyle(reads.stale.isEmpty ? WTheme.negative : WTheme.warning)
                    Button("Try again") { Task { await load() } }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if store.agency.isEmpty, store.loaded {
                ContentUnavailableView("Agency not available", systemImage: "lock",
                                       description: Text(store.issue ?? "This agency couldn\u{2019}t be read for your account."))
            }
        }
        .navigationTitle("Billing")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: store.scope) { await load() }
        .refreshable {
            await store.load(env.api, env.session)
            await load()
        }
    }

    /// Shared client sends and AI, then each client's share; a figure the server omits reads "Not listed", never zero.
    @ViewBuilder private func planDetails(_ plan: WorkspaceDocument) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            planLine("Shared sends",
                     plan.agencyHas("monthly_send_pool") ? "\(AgencyFormat.sends(plan.int64("monthly_send_pool"))) a month" : "Not listed")
            if let shared = plan.double("agency_ai_allowance_usd"), shared > 0 {
                planLine("Shared AI", "\(AgencyFormat.usd(shared)) a month")
            }
            if let workspace = plan.double("monthly_allowance_usd"), workspace > 0 {
                planLine("AI per client workspace", "\(AgencyFormat.usd(workspace)) a month")
            }
            if plan.int("account_limit") > 0 {
                planLine("Mailboxes per workspace", plan.int("account_limit").formatted())
            }
            if plan.int64("max_contacts") > 0 {
                planLine("Contacts per workspace", AgencyFormat.sends(plan.int64("max_contacts")))
            }
        }
    }

    private func planLine(_ title: String, _ value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                Spacer(minLength: 8)
                Text(value).monospacedDigit().foregroundStyle(WTheme.ink)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(value).monospacedDigit().foregroundStyle(WTheme.ink)
            }
        }
        .font(.subheadline)
        .foregroundStyle(WTheme.inkSecondary)
    }

    /// A missing price reads "not listed", never $0; yearly shows the year's cost with its monthly equivalent.
    private func priceLine(_ plan: WorkspaceDocument) -> String {
        guard let monthly = plan.double("price") else { return "Price not listed" }
        let month = monthly > 0 ? "\(AgencyFormat.usd(monthly)) a month" : "No charge"
        if let yearly = plan.double("price_yearly"), yearly > 0 {
            return "\(month) · \(AgencyFormat.usd(yearly)) a year (\(AgencyFormat.usd(yearly / 12)) a month)"
        }
        return month
    }

    /// "Current", with the billed period when the agency is on a Stripe subscription.
    private func currentLabel(_ agency: WorkspaceDocument) -> String {
        switch agency.text("billing_interval") {
        case "year": "Current · yearly"
        case "month": "Current · monthly"
        default: "Current"
        }
    }

    @ViewBuilder private var topup: some View {
        let t = reads["topup"]
        if !t.isEmpty, t.flag("available") {
            Section {
                LabeledContent("Automatic extra sends", value: t.flag("enabled") ? "On" : "Off")
                if t.flag("enabled") {
                    LabeledContent("Buys when under", value: "\(AgencyFormat.sends(t.int64("threshold_sends"))) sends")
                    LabeledContent("Most packs a period", value: "\(t.int("max_packs"))")
                    LabeledContent("Bought this period", value: "\(t.int("bought_this_period"))")
                }
                LabeledContent("Pack", value: "\(AgencyFormat.sends(t.int64("pack_sends"))) sends for \(AgencyFormat.cents(t.int64("pack_price_cents")))")
                card(t)
                failure(t)
            } header: {
                Text("Send pool top-up")
            }
        }
    }

    @ViewBuilder private var aiTopup: some View {
        let t = reads["aiTopup"]
        if !t.isEmpty, t.flag("available") {
            Section {
                LabeledContent("Automatic AI top-up", value: t.flag("enabled") ? "On" : "Off")
                if t.flag("enabled") {
                    LabeledContent("Adds when under", value: AgencyFormat.usd(t, "threshold_usd"))
                    LabeledContent("Adds", value: AgencyFormat.usd(t, "amount_usd"))
                    LabeledContent("Most a period", value: AgencyFormat.usd(t, "limit_usd"))
                    LabeledContent("Added this period", value: AgencyFormat.usd(t, "added_this_period_usd"))
                }
                card(t)
                failure(t)
            } header: {
                Text("AI balance top-up")
            }
        }
    }

    @ViewBuilder private func card(_ t: WorkspaceDocument) -> some View {
        let card = t.object("card")
        if !card.isEmpty {
            LabeledContent("Card", value: "\(card.text("brand").workspaceLabel) ending \(card.text("last4"))")
        } else if t.flag("card_missing") {
            LabeledContent("Card", value: "None saved")
        }
    }

    @ViewBuilder private func failure(_ t: WorkspaceDocument) -> some View {
        switch t.text("failure") {
        case "": EmptyView()
        case "no_payment_method":
            Label("Turned itself off: no card is saved.", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
        case "card_declined":
            Label("Turned itself off: the card was declined.", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
        default:
            Label("Turned itself off.", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
        }
    }

    private func load() async {
        var paths = ["plans": "agency/plans"]
        // Auto top-ups are read for any staff role (`AutoTopup` checks staff); changing them is not offered here.
        if !store.agency.isEmpty, store.billingEnabled {
            paths["topup"] = store.base + "/billing/auto-topup"
            paths["aiTopup"] = store.base + "/billing/ai-auto-topup"
        }
        await reads.load(env.api, env.session, store: store, paths)
    }
}

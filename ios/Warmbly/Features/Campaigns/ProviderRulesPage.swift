import SwiftUI

/// Adds, edits and removes a campaign's provider rules, and shows who may write to whom under them.
struct CampaignProviderRulesPage: View {
    @Environment(AppEnvironment.self) private var env
    let campaign: Campaign
    /// Runs after the server answered a save, so the screen behind reads the campaign again.
    let saved: @MainActor () async -> Void

    private let original: CampaignProviderRules
    @State private var rules: CampaignProviderRules
    @State private var pool = CampaignProviderPool()
    /// The member, role and workspace this page opened for; a save under any other is refused.
    @State private var openedFor: String?

    init(campaign: Campaign, saved: @escaping @MainActor () async -> Void) {
        self.campaign = campaign
        self.saved = saved
        original = campaign.espRules ?? CampaignProviderRules()
        _rules = State(initialValue: original)
    }

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var canEdit: Bool { access.editCampaign }

    var body: some View {
        WorkspaceEditor("Provider rules", valid: canEdit && rules != original && rules.valid, save: save) {
            Section {
                if canEdit { addMenu } else if rules.isEmpty { Text("No provider rules").foregroundStyle(WTheme.inkSecondary) }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Treat leads on one email provider differently: skip them, choose who may write to them, or cap how many go out a day. Leads without a rule follow ESP matching.")
                    if rules.skipsEveryone {
                        Text("These rules skip everyone, so the campaign would email nobody. Leave at least one provider.")
                            .foregroundStyle(WTheme.negative)
                    }
                }
            }
            ForEach(rules.keys, id: \.self) { key in
                ProviderRuleSection(rules: $rules, provider: key, pool: pool, disabled: !canEdit)
            }
            if access.readExtras {
                ProviderCoverageSection(rules: rules, mode: campaign.espMatchMode ?? "off", pool: pool, retry: load)
            }
        }
        .readableMargins()
        .onAppear { if openedFor == nil { openedFor = env.session.shellIdentity } }
        .task { await pool.load(env.api, campaign: campaign, session: env.session) }
    }

    private func load() {
        Task { await pool.load(env.api, campaign: campaign, session: env.session) }
    }

    private var addMenu: some View {
        Menu {
            Section("Everyone on") { choices(CampaignProvider.families) }
            Section("One provider") { choices(CampaignProvider.hosts) }
        } label: {
            Label("Add a provider rule", systemImage: "plus")
        }
    }

    private func choices(_ keys: [String]) -> some View {
        ForEach(keys.filter { !rules.has($0) }, id: \.self) { key in
            Button(CampaignProvider.label(key)) { withAnimation(.snappy) { rules.add(key) } }
        }
    }

    private func save() async throws {
        guard openedFor == env.session.shellIdentity, canEdit else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
        let path = "campaigns/\(campaign.id)"
        let wanted = rules
        // A save replaces every rule, so one a teammate added meanwhile is never dropped unseen.
        let fresh: Campaign = try await env.api.get(path)
        guard (fresh.espRules ?? CampaignProviderRules()) == original else {
            throw WorkspaceIssue("The provider rules changed since you opened them. Go back and open them again before saving.")
        }
        let answer: Campaign = try await env.api.patch(path, body: CampaignUpdateBody(espRules: wanted))
        await saved()
        guard let kept = answer.espRules, kept.matches(wanted) else {
            throw WorkspaceIssue("The server did not store the provider rules. Try again in a few minutes.")
        }
    }
}

// MARK: - One rule

private struct ProviderRuleSection: View {
    @Binding var rules: CampaignProviderRules
    let provider: String
    let pool: CampaignProviderPool
    let disabled: Bool

    private var action: String { rules.action(provider) }
    private var name: String { CampaignProvider.label(provider) }

    private var hint: String? {
        let carved = CampaignProvider.isFamily(provider) ? rules.carvedOut(of: provider) : []
        if !carved.isEmpty { return "Except \(carved.map(CampaignProvider.label).joined(separator: ", ")), with its own rule" }
        switch provider {
        case "google": return "Google Workspace and Gmail"
        case "microsoft": return "Microsoft 365 and Outlook.com"
        case "other": return "Everyone not on Google or Microsoft"
        default: return nil
        }
    }

    var body: some View {
        Section {
            title
            Picker("Action", selection: Binding(get: { action }, set: { rules.setAction(provider, $0) })) {
                ForEach(CampaignProviderRules.actions, id: \.0) { Text($0.1).tag($0.0) }
                if !CampaignProviderRules.known(action) { Text(action.workspaceLabel).tag(action) }
            }
            .pickerStyle(.menu)
            .disabled(disabled)
            .accessibilityLabel("What to do with \(name) leads")
            if CampaignProviderRules.selects(action) { senders }
            if action != "skip" { limit }
            if !disabled {
                Button("Remove rule", role: .destructive) { withAnimation(.snappy) { rules.remove(provider) } }
                    .accessibilityLabel("Remove the rule for \(name)")
            }
        } footer: {
            if let issue = rules.issue(provider) {
                Text(issue).foregroundStyle(WTheme.negative)
            } else if action == "skip" {
                Text("No emails go to these leads, and leads already in the sequence get no further steps.")
            } else if !CampaignProviderRules.known(action) {
                Text("This rule is newer than the app. It is kept as it is unless you change it.")
            }
        }
    }

    private var title: some View {
        HStack(spacing: 12) {
            ProviderMark(mark: CampaignProvider.mark(provider), size: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline)
                if let hint { Text(hint).font(.footnote).foregroundStyle(WTheme.inkSecondary) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var senders: some View {
        NavigationLink {
            ProviderRuleSenderPicker(rules: $rules, provider: provider, pool: pool)
        } label: {
            LabeledContent("Senders") {
                Text(sendersLabel).multilineTextAlignment(.trailing).lineLimit(3)
            }
        }
        .disabled(disabled)
    }

    private var sendersLabel: String {
        let providers = CampaignProvider.ordered(rules.senders(provider)).map { "All \(CampaignProvider.label($0))" }
        let single = rules.mailboxes(provider).count
        let parts = providers + (single > 0 ? ["\(single) mailbox\(single == 1 ? "" : "es")"] : [])
        return parts.isEmpty ? "None" : parts.joined(separator: ", ")
    }

    private var limit: some View {
        PreciseIntegerField(title: "Daily limit", state: .whole(rules.dailyLimit(provider)), range: CampaignProviderRules.dailyLimits,
                            format: { $0 == 0 ? "No limit" : "\($0.formatted()) emails / day" }, steps: [1, 10],
                            note: "0 is no limit.", disabled: disabled) { new in
            if let new { rules.setDailyLimit(provider, new) }
        }
    }
}

// MARK: - Sender picker

/// Chooses whole providers and single mailboxes for one rule.
private struct ProviderRuleSenderPicker: View {
    @Binding var rules: CampaignProviderRules
    let provider: String
    let pool: CampaignProviderPool
    @State private var search = ""

    private var term: String { search.trimmingCharacters(in: .whitespaces).lowercased() }

    /// The families, the providers the pool has, and whatever is already picked.
    private var providers: [String] {
        let present = Set(pool.pool.map { CampaignProvider.host(of: $0) }).subtracting([""])
        return CampaignProvider.ordered(Set(CampaignProvider.families).union(present).union(rules.senders(provider)))
            .filter { term.isEmpty || CampaignProvider.label($0).lowercased().contains(term) }
    }

    private struct Row: Identifiable {
        let id: String
        let email: String
        let mark: MailboxBrand.Mark
    }

    private var mailboxes: [Row] {
        let known = Dictionary(pool.mailboxes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let inPool = Set(pool.pool.map(\.id))
        // A mailbox picked earlier stays listed after it leaves the pool, so it can be taken off.
        let outside = rules.mailboxes(provider).filter { !inPool.contains($0) }
        let rows = pool.pool.map(row) + outside.map { id in
            known[id].map(row) ?? Row(id: id, email: pool.complete ? "Removed mailbox" : "Mailbox \(id.prefix(8))", mark: .server)
        }
        return rows.filter { term.isEmpty || $0.email.lowercased().contains(term) }
    }

    private func row(_ account: CampaignSenderAccount) -> Row {
        Row(id: account.id, email: account.email ?? "Mailbox", mark: MailboxBrand(provider: account.provider, mailHost: account.mailHost).mark)
    }

    var body: some View {
        let providers = providers
        let mailboxes = mailboxes
        List {
            if !providers.isEmpty {
                Section("Every mailbox on") {
                    ForEach(providers, id: \.self) { key in
                        choice(CampaignProvider.label(key), mark: CampaignProvider.mark(key), on: rules.senders(provider).contains(key)) {
                            rules.setSenders(provider, Self.toggled(key, in: rules.senders(provider)))
                        }
                    }
                }
            }
            if !mailboxes.isEmpty {
                Section("One mailbox") {
                    ForEach(mailboxes) { item in
                        choice(item.email, mark: item.mark, on: rules.mailboxes(provider).contains(item.id)) {
                            rules.setMailboxes(provider, Self.toggled(item.id, in: rules.mailboxes(provider)))
                        }
                    }
                }
            }
            if pool.loading, !pool.complete {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading mailboxes").foregroundStyle(WTheme.inkSecondary)
                }
            } else if pool.failed {
                Text("Mailboxes couldn't be loaded. Go back and try again to pick single ones.").foregroundStyle(WTheme.inkSecondary)
            } else if providers.isEmpty, mailboxes.isEmpty {
                Text("No matches.").foregroundStyle(WTheme.inkSecondary)
            }
        }
        .listStyle(.insetGrouped)
        .readableMargins()
        .searchable(text: $search, prompt: "Search providers or mailboxes")
        .navigationTitle("Senders for \(CampaignProvider.label(provider))")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func choice(_ title: String, mark: MailboxBrand.Mark, on: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack(spacing: 12) {
                ProviderMark(mark: mark, size: 20)
                Text(title).foregroundStyle(WTheme.ink).lineLimit(2)
                Spacer(minLength: 8)
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(on ? WTheme.accent : WTheme.inkTertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }

    private static func toggled(_ id: String, in list: [String]) -> [String] {
        list.contains(id) ? list.filter { $0 != id } : list + [id]
    }
}

// MARK: - Coverage

/// For each recipient provider, which of the campaign's mailboxes may write to it under the rules on screen.
private struct ProviderCoverageSection: View {
    let rules: CampaignProviderRules
    let mode: String
    let pool: CampaignProviderPool
    let retry: () -> Void

    private struct Row: Identifiable {
        let id: String
        let coverage: CampaignProviderCoverage
        let nested: Bool
    }

    /// A single provider with its own rule sits under the family it is carved out of.
    private var rows: [Row] {
        CampaignProvider.families.flatMap { [$0] + rules.carvedOut(of: $0) }.map {
            Row(id: $0, coverage: .of($0, rules: rules, mode: mode, pool: pool.pool), nested: !CampaignProvider.isFamily($0))
        }
    }

    private var modeLabel: String {
        switch mode {
        case "prefer": "Prefer same"
        case "strict": "Strict same"
        default: "Matching off"
        }
    }

    var body: some View {
        Section {
            if pool.failed {
                Text("Not every mailbox could be loaded, so provider matching is not shown.").foregroundStyle(WTheme.inkSecondary)
                Button("Try again", action: retry)
            } else if !pool.complete {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking your mailboxes").foregroundStyle(WTheme.inkSecondary)
                }
            } else if pool.pool.isEmpty {
                Text("No active mailboxes resolve for this campaign yet, so there's nothing to match against. Add mailboxes or tags under Senders.")
                    .foregroundStyle(WTheme.warning)
            } else {
                mailboxes
                ForEach(rows) { row($0) }
            }
        } header: {
            Text("Coverage · \(modeLabel)")
        } footer: {
            if pool.complete, !pool.pool.isEmpty { notes }
        }
    }

    private var mailboxes: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Your mailboxes").font(.footnote).foregroundStyle(WTheme.inkSecondary)
            RecipientFlow(spacing: 8) {
                ForEach(CampaignProviderCoverage.byFamily(pool.pool)) { item in
                    HStack(spacing: 6) {
                        ProviderMark(mark: CampaignProvider.mark(item.family), size: 14)
                        Text("\(item.family == "other" ? "Other / SMTP" : CampaignProvider.label(item.family)) \(item.count.formatted())")
                            .monospacedDigit()
                    }
                    .font(.footnote)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(WTheme.fill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func row(_ row: Row) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ProviderMark(mark: CampaignProvider.mark(row.id), size: 20)
                .opacity(row.coverage.status == .skipped ? 0.45 : 1)
            VStack(alignment: .leading, spacing: 6) {
                Text(row.id == "other" ? "Other providers" : "\(CampaignProvider.label(row.id)) recipients")
                    .font(.subheadline.weight(.medium))
                if let leads = leads(row.id) {
                    Text("\(leads.formatted()) \(leads == 1 ? "lead" : "leads")").font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
                via(row.coverage)
                if rules.dailyLimit(row.id) > 0, row.coverage.status != .skipped {
                    Text("Max \(rules.dailyLimit(row.id).formatted()) a day").font(.footnote).monospacedDigit().foregroundStyle(WTheme.inkSecondary)
                }
            }
            Spacer(minLength: 8)
            StatusPill(text: row.coverage.status.label, tone: row.coverage.status.tone)
        }
        .padding(.leading, row.nested ? 20 : 0)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// A family's count includes the leads its single-provider rules take, so it is left out beside one.
    private func leads(_ key: String) -> Int? {
        rules.carvedOut(of: key).isEmpty ? pool.leads?.count(key) : nil
    }

    @ViewBuilder
    private func via(_ coverage: CampaignProviderCoverage) -> some View {
        if let note = coverage.note {
            Text(note).font(.footnote).foregroundStyle(coverage.status == .waiting ? WTheme.negative : WTheme.inkSecondary)
        } else if coverage.via.isEmpty {
            Text("Via any mailbox in the pool").font(.footnote).foregroundStyle(WTheme.inkSecondary)
        } else {
            RecipientFlow(spacing: 6) {
                ForEach(coverage.via) { chip($0) }
            }
        }
    }

    private func chip(_ via: CampaignProviderCoverage.Via) -> some View {
        let extra = switch via.use {
        case .match: ""
        case .wildcard: " any"
        case .fallback: " fallback"
        }
        return HStack(spacing: 4) {
            ProviderMark(mark: CampaignProvider.mark(via.family), size: 12)
            Text("×\(via.count.formatted())\(extra)").monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(via.use == .match ? WTheme.ink : WTheme.inkSecondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(via.use == .match ? WTheme.accentSoft : WTheme.fill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Via \(via.count) \(via.family == "other" ? "other" : CampaignProvider.label(via.family)) mailbox\(via.count == 1 ? "" : "es")\(extra)")
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 8) {
            if rows.contains(where: { $0.coverage.status == .waiting }) {
                Text("Leads marked Waiting are not emailed until the campaign has a mailbox that is allowed to write to them. Add one under Senders or loosen the setting.")
                    .foregroundStyle(WTheme.warning)
            }
            if let count = pool.leads?.undetected, count > 0 {
                Text("\(count.formatted()) \(count == 1 ? "lead's provider is" : "leads' providers are") still being read from their domain's mail records. \(rules.isEmpty ? "Until then only their address is used, so a gmail.com or outlook.com lead still matches." : "They are not emailed until it is known.")")
            }
            Text(modeNote)
            if !rules.isEmpty {
                Text("Rules pick the mailbox for a lead's first email. Skips and daily limits also cover follow-ups.")
            }
        }
    }

    private var modeNote: String {
        switch mode {
        case "strict":
            "Strict sends Google and Microsoft recipients\(rules.isEmpty ? "" : " without a rule") only from a same-provider mailbox and holds them until one frees up. Other SMTP/IMAP mailboxes only carry recipients on other providers under strict."
        case "prefer":
            "Prefer uses a same-provider mailbox when one has capacity, otherwise it falls back to another provider\(rules.isEmpty ? "" : ", for leads without a rule"). It never holds a recipient, and SMTP/IMAP mailboxes can carry any provider."
        default:
            "Provider matching is off: \(rules.isEmpty ? "any recipient" : "leads without a rule") can be emailed from any mailbox in the pool."
        }
    }
}

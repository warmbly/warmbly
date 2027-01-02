import SwiftUI

/// Words the access an app, the CLI or an AI agent asks for: a few rows on the review, every permission behind them.
/// Mirrors the web's `cli/access.ts` and `oauth/authorize/RequestedAccess.tsx`.
struct AccessRow: Identifiable {
    let scopes: [String]
    let title: String
    let symbol: String
    var detail: String?

    var id: String { scopes.joined(separator: " ") + title }
}

enum AccessSummary {
    private struct Group {
        let title: String
        let symbol: String
        /// Each scope on its own, in order, for a combination no summary covers.
        let scopes: [(name: String, phrase: String)]
        /// One sentence for exactly these scopes.
        var summaries: [(scopes: Set<String>, text: String)] = []
    }

    private static let groups: [Group] = [
        Group(title: "Contacts and deals", symbol: "person.2", scopes: [
            ("read_contacts", "view contacts"),
            ("write_contacts", "add and edit contacts"),
            ("bulk_contacts", "import, export and delete contacts in bulk"),
            ("read_crm", "view deals and tasks"),
            ("write_crm", "manage deals and tasks"),
            ("import_tools", "bring data over from another tool")
        ], summaries: [
            (["read_contacts", "write_contacts", "bulk_contacts", "read_crm", "write_crm", "import_tools"],
             "Manage contacts, deals and tasks. Import, export and delete in bulk."),
            (["read_contacts", "read_crm"], "View contacts, deals and tasks.")
        ]),
        Group(title: "Campaigns and templates", symbol: "megaphone", scopes: [
            ("read_campaigns", "view campaigns"),
            ("write_campaigns", "create, edit and delete campaigns"),
            ("bulk_campaigns", "change campaigns in bulk"),
            ("read_templates", "view templates"),
            ("write_templates", "edit templates")
        ], summaries: [
            (["read_campaigns", "write_campaigns", "bulk_campaigns", "read_templates", "write_templates"],
             "Create, edit and delete campaigns, sequences and templates."),
            (["read_campaigns", "read_templates"], "View campaigns, sequences and templates.")
        ]),
        Group(title: "Mailboxes and domains", symbol: "tray.2", scopes: [
            ("read_emails", "view mailboxes"),
            ("write_emails", "change mailbox limits and warmup"),
            ("connect_emails", "connect mailboxes"),
            ("warmup_routing", "manage warmup routing"),
            ("read_store", "view domains, orders and store prices"),
            ("manage_store", "buy, renew and cancel domains and mailboxes with your balance")
        ], summaries: [
            (["read_emails", "write_emails", "connect_emails", "warmup_routing", "read_store", "manage_store"],
             "Connect mailboxes and change their limits and warmup. Buy, renew and cancel domains and mailboxes with your balance."),
            (["read_emails", "write_emails", "connect_emails", "warmup_routing", "read_store"],
             "Connect mailboxes and change their limits and warmup. View your domains and orders."),
            (["read_emails", "read_store"], "View mailboxes, domains and orders.")
        ]),
        Group(title: "Inbox and social", symbol: "bubble.left.and.bubble.right", scopes: [
            ("read_unibox", "read your inbox"),
            ("write_unibox", "send and reply to email"),
            ("read_social", "read social conversations and search LinkedIn"),
            ("manage_social", "reply on social and connect accounts, which can charge your balance")
        ], summaries: [
            (["read_unibox", "write_unibox", "read_social", "manage_social"],
             "Read, send and reply to email and social messages. Connect social accounts, which can charge your balance."),
            (["read_unibox", "read_social"], "Read your inbox and social conversations, and search LinkedIn.")
        ]),
        Group(title: "AI and integrations", symbol: "sparkles", scopes: [
            ("ai_agent", "use AI tools with your AI balance"),
            ("ai_research", "research contacts with your AI balance"),
            ("integrations", "manage connected services"),
            ("webhooks", "manage webhooks"),
            ("realtime_subscribe", "receive live events"),
            ("graphkit", "use your GraphKit tools as you, which can send, spend or delete")
        ], summaries: [
            (["ai_agent", "ai_research", "integrations", "webhooks", "realtime_subscribe", "graphkit"],
             "Use your AI balance, connected services and webhooks. Use your GraphKit tools as you, which can send, spend or delete."),
            (["ai_agent", "ai_research", "integrations", "webhooks", "realtime_subscribe"],
             "Use your AI balance, and manage connected services and webhooks.")
        ]),
        Group(title: "Reports and activity", symbol: "chart.bar", scopes: [
            ("read_analytics", "view analytics"),
            ("manage_reports", "create, share and email reports"),
            ("read_audit_logs", "view the audit log"),
            ("read_team", "view your team")
        ], summaries: [
            (["read_analytics", "manage_reports", "read_audit_logs", "read_team"],
             "Create, share and email reports. View analytics, your team and the audit log."),
            (["read_analytics", "read_audit_logs", "read_team"], "View analytics, your team and the audit log.")
        ]),
        Group(title: "Launch campaigns", symbol: "paperplane", scopes: [
            ("send_campaigns", "start and stop campaigns, which sends real email from your mailboxes")
        ]),
        Group(title: "Team and API keys", symbol: "key", scopes: [
            ("manage_team", "invite and remove members and change their roles"),
            ("api_keys", "create and revoke API keys")
        ])
    ]

    private static let areas: [(name: String, scopes: [String])] = [
        ("contacts", ["read_contacts", "write_contacts", "bulk_contacts", "import_tools"]),
        ("deals", ["read_crm", "write_crm"]),
        ("campaigns", ["read_campaigns", "write_campaigns", "bulk_campaigns", "read_templates", "write_templates"]),
        ("mailboxes", ["read_emails", "write_emails", "connect_emails", "warmup_routing", "read_store"]),
        ("inbox", ["read_unibox", "read_social"]),
        ("reports", ["read_analytics", "manage_reports", "read_audit_logs", "read_team"]),
        ("integrations", ["integrations", "webhooks", "realtime_subscribe"])
    ]

    /// What these permissions do in the member's name or with their money, worded for the summary row.
    private static let sends: [(String, String)] = [
        ("send_campaigns", "launch campaigns"), ("write_unibox", "send email"), ("manage_reports", "email reports"),
        ("manage_social", "message on social")
    ]
    private static let reachesPeopleOrMoney: Set<String> = [
        "send_campaigns", "write_unibox", "manage_reports", "manage_store", "manage_social", "graphkit"
    ]

    /// The review's rows: what it works on, what it does in your name or with your money, and who it can let in.
    static func rows(_ granted: [String]) -> [AccessRow] {
        let held = granted.map { $0.lowercased() }
        func has(_ names: String...) -> [String] { names.filter(held.contains) }
        var rows: [AccessRow] = []

        let touched = areas.filter { area in area.scopes.contains(where: held.contains) }
        let work = touched.flatMap { $0.scopes.filter(held.contains) }
        if !work.isEmpty {
            let viewing = work.allSatisfy { $0.hasPrefix("read_") }
            rows.append(AccessRow(scopes: work, title: viewing ? "View your workspace" : "Work in your workspace",
                                  symbol: "briefcase", detail: sentence(touched.map(\.name))))
        }

        let ai = has("ai_agent", "ai_research")
        let acts = has("send_campaigns", "write_unibox", "manage_reports", "manage_social", "manage_store", "graphkit")
        if !acts.isEmpty {
            let sending = !has("send_campaigns", "write_unibox", "manage_reports", "manage_social", "graphkit").isEmpty
            let spending = !has("manage_store", "manage_social", "graphkit").isEmpty
            var parts = sends.filter { held.contains($0.0) }.map(\.1)
            if !has("manage_store", "manage_social").isEmpty { parts.append("buy with your balance") }
            if !ai.isEmpty { parts.append("use AI") }
            if held.contains("graphkit") { parts.append("act in GraphKit") }
            rows.append(AccessRow(scopes: acts + ai,
                                  title: sending && spending ? "Send and spend for you" : sending ? "Send for you" : "Spend your balance",
                                  symbol: "paperplane", detail: sentence(parts)))
        } else if !ai.isEmpty {
            rows.append(AccessRow(scopes: ai, title: "Use your AI balance", symbol: "sparkles", detail: "Run AI tools and contact research."))
        }

        let people = has("manage_team", "api_keys")
        if !people.isEmpty {
            var parts: [String] = []
            if people.contains("manage_team") { parts.append("invite and remove members") }
            if people.contains("api_keys") { parts.append("create and revoke keys") }
            let title = people.count == 2 ? "Manage your team and API keys" : people[0] == "manage_team" ? "Manage your team" : "Manage API keys"
            rows.append(AccessRow(scopes: people, title: title, symbol: "key", detail: sentence(parts)))
        }

        // A permission this build has no words for is still shown.
        let shown = Set(rows.flatMap(\.scopes))
        return rows + unknown(held.filter { !shown.contains($0) })
    }

    /// Every granted permission, grouped.
    static func allRows(_ granted: [String]) -> [AccessRow] {
        var left = granted.map { $0.lowercased() }
        var rows: [AccessRow] = []
        for group in groups {
            let held = group.scopes.filter { left.contains($0.name) }
            guard !held.isEmpty else { continue }
            let names = held.map(\.name)
            left.removeAll(where: names.contains)
            let summary = group.summaries.first { $0.scopes == Set(names) }?.text
            rows.append(AccessRow(scopes: names, title: group.title, symbol: group.symbol, detail: summary ?? sentence(held.map(\.phrase))))
        }
        return rows + unknown(left)
    }

    private static func unknown(_ scopes: [String]) -> [AccessRow] {
        scopes.map { AccessRow(scopes: [$0], title: $0.workspaceLabel, symbol: "key") }
    }

    /// Whether nothing here contacts anyone or spends the balance on a purchase.
    static func staysInside(_ granted: [String]) -> Bool {
        !granted.contains { reachesPeopleOrMoney.contains($0.lowercased()) }
    }

    private static func sentence(_ parts: [String]) -> String {
        let joined = parts.count < 2 ? parts.joined() : parts.dropLast().joined(separator: ", ") + " and " + (parts.last ?? "")
        return joined.prefix(1).uppercased() + joined.dropFirst() + "."
    }
}

// MARK: - Shared review pieces

/// Who Warmbly cannot vouch for, and what that asks of the person approving.
struct AccessWarning: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.shield")
                .foregroundStyle(WTheme.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Check the app you’re connecting").font(.subheadline.weight(.semibold)).foregroundStyle(WTheme.ink)
                Text(text).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WTheme.warning.opacity(0.28), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

struct AccessRowView: View {
    let row: AccessRow
    var detailed = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: row.symbol)
                .foregroundStyle(WTheme.inkSecondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).font(.subheadline.weight(.semibold)).foregroundStyle(WTheme.ink)
                if let detail = row.detail {
                    Text(detail).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
                if detailed {
                    Text(row.scopes.joined(separator: "  ")).font(WFont.code(11)).foregroundStyle(WTheme.inkTertiary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Every permission asked for, one tap from the summary.
struct AccessListView: View {
    let granted: [String]
    let withheld: [String]
    let footer: String

    var body: some View {
        List {
            Section {
                ForEach(AccessSummary.allRows(granted)) { AccessRowView(row: $0, detailed: true) }
            } footer: {
                Text(footer)
            }
            if !withheld.isEmpty {
                Section {
                    ForEach(withheld, id: \.self) { Text($0.workspaceLabel) }
                } header: {
                    Text("Not included")
                } footer: {
                    Text("Your role in this workspace doesn’t include these permissions.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Requested access")
        .navigationBarTitleDisplayMode(.inline)
    }
}

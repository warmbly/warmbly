import SwiftUI

/// Every client's mailboxes, newest first, excluding clients where the caller sees only selected mailboxes.
struct AgencyMailboxesView: View {
    let store: AgencyStore
    @State private var clients: [String] = []
    @State private var attention = false
    @State private var search = ""
    @State private var term = ""

    private var query: WorkspaceQuery {
        var params = ["limit": "50"]
        let known = Set(store.clientOptions.map(\.id))
        let chosen = clients.filter { known.contains($0) }
        if !chosen.isEmpty { params["client"] = chosen.joined(separator: ",") }
        if attention { params["attention"] = "true" }
        if !term.isEmpty { params["q"] = term }
        return WorkspaceQuery("agency/\(store.agencyID)/mailboxes", query: params)
    }

    private var filtered: Bool { !clients.isEmpty || attention || !term.isEmpty }

    var body: some View {
        WorkspaceScreen("Agency mailboxes", query) {
            Section {
                AgencyClientFilter(title: "Clients", options: store.clientOptions, selected: $clients)
                Toggle("Needs attention", isOn: $attention)
            } footer: {
                Text("Disconnected, failing to sign in, or held from warmup counts as needing attention.")
            }
        } content: { page, _ in
            Section {
                if page.rows.isEmpty {
                    Text(filtered ? "No mailbox matches these filters." : "No mailboxes you can list yet. Your access in each client’s workspace decides what shows here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(WorkspaceKeyedRow.key(page.rows)) { item in
                    let mailbox = item.row
                    NavigationLink {
                        AgencyMailboxDetail(mailbox: mailbox)
                    } label: {
                        AgencyMailboxRow(mailbox: mailbox)
                    }
                }
            }
        }
        .agencySearch($search, settled: $term, prompt: "Search addresses")
    }
}

/// What state a mailbox is in, worst first.
enum AgencyMailboxStanding {
    static func of(_ m: WorkspaceDocument) -> (String, Color) {
        let hold = m.text("warmup_state")
        if m.text("status") == "revoked" { return ("Disconnected", WTheme.negative) }
        if m.text("status") != "active" { return ("Inactive", WTheme.inkSecondary) }
        if m.flag("erroring") { return ("Failing to sign in", WTheme.negative) }
        switch hold {
        case "quarantined": return ("Warmup paused", WTheme.negative)
        case "blocked": return ("Warmup blocked", WTheme.negative)
        case "throttled": return ("Warmup slowed", WTheme.warning)
        case "watch": return ("Warmup: watch", WTheme.warning)
        default: return ("Connected", WTheme.positive)
        }
    }

    static func provider(_ raw: String) -> String {
        switch raw {
        case "gmail": "Google"
        case "outlook": "Microsoft"
        case "smtp_imap": "IMAP and SMTP"
        default: raw.workspaceLabel
        }
    }
}

private struct AgencyMailboxRow: View {
    let mailbox: WorkspaceDocument

    var body: some View {
        let standing = AgencyMailboxStanding.of(mailbox)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(mailbox.text("email")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(1)
                Spacer()
                DevTag(text: standing.0, color: standing.1)
            }
            Text([mailbox.text("client"), AgencyMailboxStanding.provider(mailbox.text("provider")),
                  mailbox.flag("warmup") ? "Warmup on" : "Warmup off"].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

private struct AgencyMailboxDetail: View {
    let mailbox: WorkspaceDocument

    var body: some View {
        let standing = AgencyMailboxStanding.of(mailbox)
        List {
            Section {
                LabeledContent("Address") { Text(mailbox.text("email")).textSelection(.enabled) }
                if !mailbox.text("name").isEmpty { LabeledContent("Name", value: mailbox.text("name")) }
                LabeledContent("Client", value: mailbox.text("client"))
                LabeledContent("Provider", value: AgencyMailboxStanding.provider(mailbox.text("provider")))
                if !mailbox.text("vendor").isEmpty { LabeledContent("From vendor", value: mailbox.text("vendor").workspaceLabel) }
            }
            Section("Health") {
                LabeledContent("State") { DevTag(text: standing.0, color: standing.1) }
                LabeledContent("Warmup", value: mailbox.flag("warmup") ? "On" : "Off")
                LabeledContent("Daily campaign limit", value: mailbox.int("campaign_limit").formatted())
                LabeledContent("Connected", value: mailbox.devStamp("created_at"))
            }
            Section {
                if let id = AppLinkParser.uuid(mailbox.text("id")), let org = AppLinkParser.uuid(mailbox.text("organization_id")) {
                    // Opens the mailbox's settings in the client's workspace, asking before any switch.
                    AppLinkButton(.mailbox(id: id, tab: .setup), in: org, workspaceName: mailbox.text("client", "the client")) {
                        Label("Open settings in \(mailbox.text("client", "the client"))", systemImage: "gearshape")
                    }
                }
            } footer: {
                Text("Settings, reconnecting and warmup for this mailbox are changed in \(mailbox.text("client", "the client"))’s own workspace.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(mailbox.text("email", "Mailbox"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

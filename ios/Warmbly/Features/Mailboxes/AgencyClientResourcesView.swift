import SwiftUI

/// One client's purchased domains and mailboxes from the agency overview; manage them inside the client's workspace.
struct AgencyClientResourcesView: View {
    @Environment(AppEnvironment.self) private var env
    let agencyID: String
    let clientID: String


    var body: some View {
        WorkspaceScreen("Client resources", WorkspaceQuery("agency/\(agencyID)/store", key: "clients")) { page, _ in
            let client = page.rows.first { $0.text("organization_id") == clientID }
            if !page.root.flag("enabled") {
                Section {
                    StoreNotice(text: "The store isn't available for this agency's clients.")
                }
            } else if let client {
                summary(client)
                renewals(page.root.rows("renewals").filter { $0.text("organization_id") == clientID })
                manage(client)
            } else {
                Section {
                    StoreNotice(text: "This client isn't in your list. Clients appear when you manage mailboxes in their workspace.",
                                symbol: "lock")
                }
            }
        }
    }

    @ViewBuilder private func summary(_ client: WorkspaceDocument) -> some View {
        Section {
            LabeledContent("Client", value: client.text("name", "Client"))
            LabeledContent("Domains", value: client.int("domains").formatted())
            LabeledContent("Live mailboxes", value: "\(client.int("mailboxes_live")) of \(client.int("mailboxes_connected")) connected")
            LabeledContent("Monthly spend", value: StoreText.money(client.int("monthly_spend_micros")))
            LabeledContent("Renewals in 30 days", value: client.int("renewals_30d").formatted())
            if client.int("orders_open") > 0 {
                LabeledContent("Orders in progress", value: client.int("orders_open").formatted())
            }
            ForEach(WorkspaceKeyedRow.key(client.rows("attention").filter { $0.int("count") > 0 })) { item in
                StoreNotice(text: "\(Self.attention(item.row.text("kind"))) (\(item.row.int("count")))",
                            symbol: "exclamationmark.circle", color: WTheme.negative)
            }
        } header: {
            Text("Overview")
        } footer: {
            Text("Read only. Purchases and renewals are paid by the client.")
        }
    }

    @ViewBuilder private func renewals(_ rows: [WorkspaceDocument]) -> some View {
        if !rows.isEmpty {
            Section("Renewing in the next 30 days") {
                ForEach(WorkspaceKeyedRow.key(rows)) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.row.text("domain")).foregroundStyle(WTheme.ink)
                            Text("\(StoreText.day(item.row.text("expires_at"))) · \(StoreText.money(item.row.int("renew_micros")))")
                                .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                        }
                        Spacer()
                        if !item.row.flag("auto_renew") { StoreBadge("Auto-renew off", color: WTheme.warning) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    @ViewBuilder private func manage(_ client: WorkspaceDocument) -> some View {
        let name = client.text("name", "this client")
        Section {
            if env.session.currentOrgID == clientID {
                NavigationLink {
                    MailboxResourcesView()
                } label: {
                    WorkspaceRow("Open domains and mailboxes", "You're in \(name)'s workspace", symbol: "globe", color: WTheme.accentDeep)
                }
            } else if env.session.memberships.contains(where: { $0.organizationID == clientID }) {
                // Asks first, switches through the router, and opens the resources once the client's shell is ready.
                AppLinkButton(.mailboxResources, in: clientID, workspaceName: name) {
                    WorkspaceRow("Switch to \(name)", "Manage its domains and mailboxes there", symbol: "arrow.left.arrow.right", color: WTheme.accentDeep)
                }
            } else {
                StoreNotice(text: "You aren't a member of \(name)'s workspace, so its resources can only be read here.", symbol: "lock")
            }
        } header: {
            Text("Manage")
        }
    }

    static func attention(_ kind: String) -> String {
        switch kind {
        case "connect_failed": "Mailboxes failed to connect"
        case "billing_failed": "Payment failed"
        case "renewal_failed": "Renewal failed"
        case "auto_renew_off": "Auto-renew off"
        case "order_failed": "Order failed"
        default: kind.workspaceLabel
        }
    }
}

import SwiftUI

/// The agency sees purchases for clients whose mailboxes the caller manages.
struct AgencyStoreView: View {
    let store: AgencyStore

    var body: some View {
        WorkspaceScreen("Domains and mailboxes", WorkspaceQuery("agency/\(store.agencyID)/store", key: "clients")) { page, _ in
            let root = page.root
            if !root.flag("enabled") {
                Section {
                    Text("The store isn’t available for these clients. Clients a partner manages, and instances without the store, keep it off.")
                        .foregroundStyle(.secondary)
                }
            } else {
                let totals = root.object("totals")
                Section {
                    LabeledContent("Domains", value: totals.int("domains").formatted())
                    LabeledContent("Live mailboxes", value: totals.int("mailboxes_live").formatted())
                    LabeledContent("Monthly spend", value: AgencyOps.micros(totals.int64("monthly_spend_micros")))
                    LabeledContent("Renewals in 30 days", value: totals.int("renewals_30d").formatted())
                    if totals.int("attention") > 0 {
                        LabeledContent("Need attention") {
                            Text(totals.int("attention").formatted()).foregroundStyle(WTheme.negative)
                        }
                    }
                } header: {
                    Text("Across clients")
                } footer: {
                    Text("You can see clients whose mailboxes you manage. Each client pays for their purchases and renewals. Billing is read-only here.")
                }
                Section("Clients") {
                    WorkspaceRows(page.rows, empty: "No client has bought domains or mailboxes yet.") { client in
                        NavigationLink {
                            AgencyClientResourcesView(agencyID: store.agencyID, clientID: client.agencyOrgID)
                        } label: {
                            AgencyStoreClientRow(client: client)
                        }
                    }
                }
                let renewals = root.rows("renewals")
                if !renewals.isEmpty {
                    Section("Renewing in the next 30 days") {
                        ForEach(WorkspaceKeyedRow.key(renewals)) { item in
                            let renewal = item.row
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(renewal.text("domain")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                                    Spacer()
                                    if !renewal.flag("auto_renew") { DevTag(text: "Auto-renew off", color: WTheme.warning) }
                                }
                                Text([renewal.text("organization_name"),
                                      AgencyFormat.date(renewal.text("expires_at")),
                                      AgencyOps.micros(renewal.int64("renew_micros"))].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                            }
                            .padding(.vertical, 2)
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        }
    }
}

private struct AgencyStoreClientRow: View {
    let client: WorkspaceDocument

    var body: some View {
        let issues = client.rows("attention").filter { $0.int("count") > 0 }
        VStack(alignment: .leading, spacing: 4) {
            Text(client.text("name", "Client")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
            Text([AgencyOps.plural(client.int("domains"), "domain", "domains"),
                  "\(client.int("mailboxes_live").formatted()) live of \(client.int("mailboxes_connected").formatted()) mailboxes",
                  "\(AgencyOps.micros(client.int64("monthly_spend_micros"))) a month"].joined(separator: " · "))
                .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            let next = client.object("next_renewal")
            if !next.text("domain").isEmpty {
                Text("Next renewal: \(next.text("domain")) \(AgencyFormat.date(next.text("expires_at")))")
                    .font(.caption).foregroundStyle(WTheme.inkSecondary)
            }
            if client.int("orders_open") > 0 {
                Text(AgencyOps.plural(client.int("orders_open"), "order in progress", "orders in progress"))
                    .font(.caption).foregroundStyle(WTheme.accentDeep)
            }
            ForEach(WorkspaceKeyedRow.key(issues)) { item in
                Label("\(AgencyClientResourcesView.attention(item.row.text("kind"))) (\(item.row.int("count")))",
                      systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(WTheme.negative)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

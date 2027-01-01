import Combine
import SwiftUI

/// Cross-client agency operations: inbox, mailboxes, vendor accounts and purchases; reachable by staff anywhere.
struct AgencyOperationsView: View {
    @Environment(AppEnvironment.self) private var env
    let agencyID: String
    @State private var store: AgencyStore
    @State private var revision = 0

    init(agencyID: String) {
        self.agencyID = agencyID
        _store = State(initialValue: AgencyStore(agencyID: agencyID))
    }

    var body: some View {
        List {
            AgencyStaleNotice(store: store) { revision += 1 }
            if store.loaded, !store.agency.isEmpty {
                summary
                Section {
                    NavigationLink {
                        AgencyInboxView(store: store)
                    } label: {
                        WorkspaceRow("Inbox", inboxSubtitle, symbol: "tray.2", value: count(store.overview.object("totals").int64("replies_waiting")))
                    }
                    NavigationLink {
                        AgencyMailboxesView(store: store)
                    } label: {
                        WorkspaceRow("Mailboxes", mailboxSubtitle, symbol: "envelope.badge",
                                     color: problems > 0 ? WTheme.negative : WTheme.accentDeep,
                                     value: count(store.overview.object("totals").int64("mailboxes")))
                    }
                    NavigationLink {
                        AgencyVendorsView(store: store)
                    } label: {
                        WorkspaceRow("Inbox vendor accounts", "Held once for the agency, used in any client", symbol: "key.horizontal")
                    }
                    NavigationLink {
                        AgencyStoreView(store: store)
                    } label: {
                        WorkspaceRow("Domains and mailboxes", "Bought across your clients, read only here", symbol: "globe")
                    }
                } header: {
                    Text("Across clients")
                } footer: {
                    Text("Each list shows only the clients your own access in their workspace reaches. Your role in the agency is \(store.role.title.lowercased()).")
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { AgencyOpsStatus(store: store) }
        .navigationTitle(store.loaded ? store.name : "Agency")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: revision) { await store.load(env.api, env.session) }
        .refreshable { await store.load(env.api, env.session) }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
    }

    private var problems: Int { store.overview.object("totals").int("mailbox_problems") }

    private var inboxSubtitle: String {
        let waiting = store.overview.object("totals").int64("replies_waiting")
        return waiting > 0 ? "\(waiting.formatted()) waiting for a reply" : "Conversations from every client, read only"
    }

    private var mailboxSubtitle: String {
        problems > 0 ? "\(AgencyOps.plural(problems, "mailbox needs", "mailboxes need")) attention" : "Every client’s mailboxes on one list"
    }

    private func count(_ value: Int64) -> String { value > 0 ? value.formatted() : "" }

    @ViewBuilder private var summary: some View {
        let totals = store.overview.object("totals")
        if !totals.isEmpty {
            Section {
                LabeledContent("Clients", value: totals.int("clients").formatted())
                LabeledContent("Sent today", value: totals.int64("sent_today").formatted())
                LabeledContent("Positive replies, 7 days", value: totals.int64("positive_replies_7d").formatted())
                LabeledContent("Active campaigns", value: totals.int("active_campaigns").formatted())
            } header: {
                Text(store.name)
            } footer: {
                if let generated = store.overview.devDate("generated_at") {
                    Text("Updated \(generated.formatted(.relative(presentation: .named))).")
                }
            }
        }
    }
}

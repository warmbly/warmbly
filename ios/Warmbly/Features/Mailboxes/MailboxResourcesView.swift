import Combine
import SwiftUI

/// Store and Cloud resources; anything that charges or changes a charge is read only, the rest is managed here.
struct MailboxResourcesView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        // A workspace switch rebuilds every load below, so one workspace's purchases never show in another.
        MailboxResourcesHub()
            .id(env.session.currentOrgID ?? "")
    }
}

private struct MailboxResourcesHub: View {
    @Environment(AppEnvironment.self) private var env
    @State private var status: WorkspaceDocument?
    @State private var statusIssue: String?
    @State private var selfHosted: Bool?
    @State private var revision = 0

    var body: some View {
        let access = StoreAccess(env.session)
        List {
            if !access.read {
                Section {
                    StoreNotice(text: "Purchased domains and mailboxes need the Manage mailboxes permission in this workspace.",
                                symbol: "lock")
                }
            } else if let partner = env.session.partnerManaged {
                // A reseller sells this workspace its domains and mailboxes, so the store offers nothing here (as on the web).
                Section {
                    StoreNotice(text: "\(partner.brand) provides domains and mailboxes for this workspace, so the store is off here.",
                                symbol: "person.2.badge.gearshape")
                } header: {
                    Text("Store")
                }
            } else {
                storeSection
                if storeReachable {
                    resourceLinks(access)
                }
            }
            if selfHosted != true || env.session.can(.manageEmails) {
                cloudSection(access)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Store and cloud")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: revision) { await load(access) }
        .refreshable { await load(access) }
        .onChange(of: env.session.partnerManaged == nil) { revision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
    }

    /// The store's resources are reachable when it is on, or off with purchases still live.
    private var storeReachable: Bool {
        guard let status else { return statusIssue != nil }
        if status.flag("enabled") { return true }
        let disconnected = status.object("disconnected")
        return disconnected.int("domains") + disconnected.int("mailboxes") > 0
    }

    @ViewBuilder private var storeSection: some View {
        Section {
            if let status {
                StoreStatusRows(status: status)
            } else if let statusIssue {
                Label(statusIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                Button("Try again") { revision += 1 }
            } else {
                HStack { ProgressView(); Text("Loading…").foregroundStyle(WTheme.inkSecondary) }
            }
        } header: {
            Text("Store")
        } footer: {
            Text("Billing is read only in the app: buying, renewing, auto-renew, cancelling and the balance are shown but not changed. Domain search shows prices and buys nothing.")
        }
    }

    @ViewBuilder private func resourceLinks(_ access: StoreAccess) -> some View {
        if status?.flag("enabled") == true {
            Section {
                NavigationLink {
                    StoreDomainSearchView(currency: status?.text("currency", "USD") ?? "USD", salesPaused: status?.flag("sales_paused") ?? false)
                } label: {
                    WorkspaceRow("Search domains", "Availability, price and renewal. Read only", symbol: "magnifyingglass", color: WTheme.accentDeep)
                }
            }
        }
        Section {
            NavigationLink {
                StoreDomainsView()
            } label: {
                WorkspaceRow("Domains", "Bought and connected domains, DNS and forwarding", symbol: "globe", color: WTheme.accentDeep)
            }
            NavigationLink {
                StoreMailboxesView(photos: status?.flag("photos") ?? false)
            } label: {
                WorkspaceRow("Mailboxes", "Sender names, photos, sign-in and approvals", symbol: "envelope.badge", color: WTheme.positive)
            }
            NavigationLink {
                StoreOrdersView()
            } label: {
                WorkspaceRow("Orders", "What was bought and where each order is", symbol: "shippingbox", color: WTheme.special)
            }
        } header: {
            Text("Purchased and connected")
        }
        if access.manage {
            Section {
                NavigationLink {
                    StoreConnectDomainView()
                } label: {
                    WorkspaceRow("Connect a domain", "Add a domain registered elsewhere. Nothing is charged.", symbol: "link.badge.plus", color: WTheme.accentDeep)
                }
                NavigationLink {
                    StoreCloudflareAccountsView()
                } label: {
                    WorkspaceRow("Cloudflare accounts", "Where Warmbly writes a connected domain's records", symbol: "cloud.bolt", color: WTheme.warning)
                }
            } header: {
                Text("Your own domains")
            }
        }
    }

    /// Entries show only where the server answers: link needs Manage mailboxes, hosted instances Manage settings, code lookup anyone.
    @ViewBuilder private func cloudSection(_ access: StoreAccess) -> some View {
        Section {
            if selfHosted != false, env.session.can(.manageEmails) {
                NavigationLink {
                    CloudLinkView()
                } label: {
                    WorkspaceRow("Warmbly Cloud", "This server's link to the Warmbly warmup pool", symbol: "cloud", color: WTheme.special)
                }
            }
            if selfHosted != true {
                if env.session.can(.manageSettings) {
                    NavigationLink {
                        LinkedInstancesView()
                    } label: {
                        WorkspaceRow("Linked instances", "Self-hosted servers warming in this workspace's pool", symbol: "server.rack", color: WTheme.special)
                    }
                }
                NavigationLink {
                    PoolLinkCodeView()
                } label: {
                    WorkspaceRow("Look up a link code", "Check or decline a code a self-hosted server showed you", symbol: "number", color: WTheme.accentDeep)
                }
            }
        } header: {
            Text("Warmbly Cloud")
        } footer: {
            if selfHosted == nil {
                Text("The server didn't say whether it is self-hosted, so both sides are listed. Each answers only where it applies.")
            }
        }
    }

    private func load(_ access: StoreAccess) async {
        let api = env.api
        async let hosting = StoreServer.selfHosted(api)
        if access.read {
            do {
                let value: WorkspaceValue = try await env.api.get("store/status")
                status = value.record
                statusIssue = nil
            } catch is CancellationError {
                return
            } catch {
                // Keep a status already shown; say it is stale rather than blanking it.
                statusIssue = status == nil ? error.localizedDescription : "Couldn't refresh. Showing the last status loaded."
            }
        }
        selfHosted = await hosting
    }
}

/// The store's state as the server reports it, read only.
private struct StoreStatusRows: View {
    let status: WorkspaceDocument

    var body: some View {
        let currency = status.text("currency", "USD")
        if status.flag("enabled") {
            LabeledContent("Status") { StoreBadge(status.flag("sales_paused") ? "Purchases paused" : "Open", color: status.flag("sales_paused") ? WTheme.warning : WTheme.positive) }
            if status.flag("mailbox_orders_paused") {
                StoreNotice(text: "New mailboxes can't be ordered for a while. What you already have keeps working.", symbol: "pause.circle", color: WTheme.warning)
            }
            let providers = status.strings("providers").map(StoreText.provider)
            if !providers.isEmpty { LabeledContent("Mailbox providers", value: providers.joined(separator: ", ")) }
            if status.int("mailbox_monthly_micros") > 0 {
                LabeledContent("Mailbox price", value: StoreText.money(status.int("mailbox_monthly_micros"), currency: currency) + " a month")
            }
            let limits = status.object("limits")
            if limits.int("mailboxes_per_domain_max") > 0 {
                LabeledContent("Mailboxes per domain",
                               value: "\(limits.int("mailboxes_per_domain_recommended")) recommended, \(limits.int("mailboxes_per_domain_max")) at most")
            }
            if case .number? = status["billing_day"] {
                LabeledContent("Billing day", value: "Day \(status.int("billing_day")) of the month")
            }
            let bundle = status.object("next_bundle")
            if !bundle.text("charge_on").isEmpty {
                LabeledContent("Next mailbox charge",
                               value: "\(StoreText.money(bundle.int("amount_micros"), currency: currency)) on \(StoreText.day(bundle.text("charge_on")))")
            }
            let balance = status.object("balance")
            if case .number? = balance["balance_micros"] {
                LabeledContent("Store balance", value: StoreText.money(balance.int("balance_micros"), currency: currency))
            }
        } else {
            LabeledContent("Status") { StoreBadge("Off", color: WTheme.paused) }
            StoreNotice(text: offReason)
            let disconnected = status.object("disconnected")
            if disconnected.int("domains") + disconnected.int("mailboxes") > 0 {
                StoreNotice(text: "This workspace still has \(StoreText.plural(disconnected.int("domains"), "domain", "domains")) and \(StoreText.plural(disconnected.int("mailboxes"), "mailbox", "mailboxes")). Renewals, monthly billing and new Google connections are paused until the store is set up again.",
                            symbol: "exclamationmark.triangle", color: WTheme.warning)
            }
        }
    }

    private var offReason: String {
        switch status.text("reason") {
        case "partner_managed": return "A partner sells domains and mailboxes to this workspace, so the store is off here."
        case "not_configured":
            if status.flag("can_configure") { return "The store isn't set up on this server. As an administrator, connect it in the admin panel." }
            return status.flag("locked") ? "The store isn't set up on this server. Its administrator can connect it." : "The store isn't available on this server."
        default: return "The store isn't available for this workspace."
        }
    }
}

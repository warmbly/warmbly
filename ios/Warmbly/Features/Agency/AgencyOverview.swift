import SwiftUI

/// The agency home's totals, attention list and per-client health, each client opening on confirmation.
struct AgencyOverviewSections: View {
    let store: AgencyStore
    @Binding var opening: WorkspaceDocument?
    /// A client row asked to be viewed as a client; the home confirms before anything switches.
    @Binding var viewing: WorkspaceDocument?

    var body: some View {
        let overview = store.overview
        let totals = overview.object("totals")
        if !totals.isEmpty {
            Section {
                if totals.agencyHas("clients") {
                    LabeledContent("Clients you can see into", value: "\(totals.int("clients"))")
                }
                LabeledContent("Sent today", value: AgencyFormat.sends(totals.int64("sent_today")))
                LabeledContent("Replies waiting", value: AgencyFormat.sends(totals.int64("replies_waiting")))
                LabeledContent("Positive replies, 7 days", value: AgencyFormat.sends(totals.int64("positive_replies_7d")))
                LabeledContent("Active campaigns", value: "\(totals.int("active_campaigns"))")
                LabeledContent("Mailboxes") {
                    let problems = totals.int("mailbox_problems")
                    Text(problems > 0 ? "\(totals.int("mailboxes")), \(problems) need attention" : "\(totals.int("mailboxes"))")
                        .foregroundStyle(problems > 0 ? WTheme.warning : WTheme.inkSecondary)
                }
                let usage = overview.object("usage")
                if !usage.isEmpty {
                    LabeledContent("Send pool", value: usage.flag("unlimited")
                        ? "Unlimited"
                        : "\(AgencyFormat.sends(usage.int64("used"))) of \(AgencyFormat.sends(usage.int64("total")))")
                }
            } header: {
                Text("Across clients")
            } footer: {
                Text("Counts cover the clients you can see into. A client where you hold no membership shows only its pool use.")
            }
        }
        let attention = overview.rows("attention")
        if !attention.isEmpty {
            Section("Needs attention") {
                ForEach(Array(attention.enumerated()), id: \.offset) { _, item in
                    let client = item.text("organization_id")
                    let row = AgencyAttentionRow(item: item)
                    if client.isEmpty {
                        row
                    } else {
                        Button { opening = store.overviewRow(client).isEmpty ? clientDoc(client, item.text("client_name")) : store.overviewRow(client) } label: { row }
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
        let clients = overview.rows("clients")
        if !clients.isEmpty {
            Section("Clients") {
                ForEach(clients, id: \.agencyOrgID) { client in
                    Button { opening = client } label: { AgencyOverviewClientRow(client: client) }
                        .buttonStyle(.borderless)
                        .contextMenu {
                            if client.text("access") != "none" {
                                Button("View as client", systemImage: "eye") { viewing = client }
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            if client.text("access") != "none" {
                                Button("View as client", systemImage: "eye") { viewing = client }.tint(.indigo)
                            }
                        }
                }
            }
        }
    }

    private func clientDoc(_ id: String, _ name: String) -> WorkspaceDocument {
        ["organization_id": .string(id), "name": .string(name)]
    }
}

private struct AgencyAttentionRow: View {
    let item: WorkspaceDocument

    var body: some View {
        let count = item.int64("count")
        let who = item.text("client_name")
        let text: String = switch item.text("kind") {
        case "mailbox_disconnected": "\(count) mailbox\(count == 1 ? "" : "es") disconnected"
        case "mailbox_held": "\(count) mailbox\(count == 1 ? "" : "es") held by warmup health"
        case "bounce_spike": "Bounce rate \((item.double("rate") ?? 0).formatted(.percent.precision(.fractionLength(1)))) over 7 days"
        case "campaigns_paused_limits": "\(count) campaign\(count == 1 ? "" : "s") paused by limits"
        case "campaigns_paused_billing": "\(count) campaign\(count == 1 ? "" : "s") paused by billing"
        case "client_cap_near": "Near its monthly send cap"
        case "pool_low": "The shared send pool is running low"
        default: item.text("kind").workspaceLabel
        }
        let critical = item.text("severity") == "critical" || item.text("severity") == "high"
        WorkspaceRow(text, who.isEmpty ? "Agency" : who, symbol: critical ? "exclamationmark.octagon" : "exclamationmark.triangle",
                     color: critical ? WTheme.negative : WTheme.warning)
    }
}

private struct AgencyOverviewClientRow: View {
    let client: WorkspaceDocument

    var body: some View {
        let access = client.text("access")
        var parts: [String] = []
        // A section is absent when the caller may not read it; nothing absent is shown as zero.
        if let campaigns = client["campaigns"]?.record, !campaigns.isEmpty {
            parts.append("\(AgencyFormat.sends(campaigns.int64("sent_today"))) sent today")
            let week = campaigns.int64("sent_7d")
            parts.append("\(AgencyFormat.sends(week)) in 7 days")
            // No sends, no rate: a bounce percentage over nothing would be invented.
            if week > 0, let rate = campaigns.double("bounce_rate_7d") {
                let high = week >= 20 && rate >= 0.05
                parts.append("\(high ? "High bounce" : "Bounce") \(rate.formatted(.percent.precision(.fractionLength(1))))")
            }
            let limits = campaigns.int("paused_by_limits"), billing = campaigns.int("paused_by_billing")
            if limits > 0 { parts.append("\(limits) paused by limits") }
            if billing > 0 { parts.append("\(billing) paused by billing") }
        }
        if let inbox = client["inbox"]?.record, inbox.int64("replies_waiting") > 0 {
            parts.append("\(AgencyFormat.sends(inbox.int64("replies_waiting"))) replies waiting")
        }
        if let boxes = client["mailboxes"]?.record, !boxes.isEmpty {
            let trouble = boxes.int("disconnected") + boxes.int("erroring") + boxes.int("quarantined") + boxes.int("blocked")
            parts.append(trouble > 0 ? "\(trouble) mailbox problem\(trouble == 1 ? "" : "s")" : "\(boxes.int("total")) mailboxes")
        }
        switch access {
        case "none": parts = ["You are not a member of this workspace"]
        case "restricted": parts.insert("Limited access", at: 0)
        default: break
        }
        let used = AgencyFormat.sends(client.int64("pool_used"))
        let value = client.agencyHas("monthly_send_limit") ? "\(used) / \(AgencyFormat.sends(client.int64("monthly_send_limit")))" : used
        return WorkspaceRow(client.text("name", "Client"), parts.joined(separator: " · "),
                            symbol: access == "none" ? "lock" : "building.2", color: access == "none" ? WTheme.inkSecondary : WTheme.accentDeep,
                            value: value)
            .accessibilityHint(access == "none" ? "" : "Asks whether to open this client or view it as a client.")
    }
}

extension View {
    /// Asks before switching the app into a client workspace, then switches through the session.
    func agencyOpensClient(_ client: Binding<WorkspaceDocument?>, store: AgencyStore) -> some View {
        modifier(AgencyOpenClient(client: client, store: store))
    }
}

private struct AgencyOpenClient: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router
    @Binding var client: WorkspaceDocument?
    let store: AgencyStore
    @State private var action = WorkspaceAction()

    private var orgID: String { client?.agencyOrgID ?? "" }
    private var name: String { client?.text("name", "this client") ?? "this client" }

    func body(content: Content) -> some View {
        content
            .confirmationDialog(title, isPresented: Binding(get: { client != nil }, set: { if !$0 { client = nil } }),
                                titleVisibility: .visible, presenting: client) { selected in
                let id = selected.agencyOrgID
                let opens = canOpen(id), views = canView(id)
                if opens {
                    Button("Open \(name)") { open(id) }
                }
                if views {
                    Button("View as client") { viewAsClient(id) }
                }
                if opens || views {
                    Button("Cancel", role: .cancel) {}
                } else {
                    Button("OK", role: .cancel) {}
                }
            } message: { selected in
                Text(message(selected.agencyOrgID))
            }
            .workspaceAction(action)
    }

    private var title: String {
        orgID == env.session.currentOrgID ? "\(name) is open" : "Open \(name)?"
    }

    private func member(_ id: String) -> Bool { env.session.memberships.contains { $0.organizationID == id } }

    /// A plain switch: a member there, or staff the overview says reach in, and not already open.
    private func canOpen(_ id: String) -> Bool {
        guard !id.isEmpty, id != env.session.currentOrgID, !env.session.isSwitchingOrganization else { return false }
        return member(id) || store.access(id) == "full" || store.access(id) == "restricted"
    }

    /// The same role-aware view the swipe and menu offer, when this member and agency allow it, including the open workspace.
    private func canView(_ id: String) -> Bool {
        guard ClientPreviewFlow.shared.opening == nil, env.session.activeClientPreview?.orgID != id else { return false }
        return ClientPreviewFlow.refusal(id, agencyID: store.agencyID, access: store.access(id), session: env.session) == nil
    }

    private func message(_ id: String) -> String {
        let here = id == env.session.currentOrgID
        if id.isEmpty { return "This client can\u{2019}t be opened." }
        if env.session.isSwitchingOrganization { return "A workspace is still opening. Try again in a moment." }
        if !here, !canOpen(id) {
            return "You need access to this workspace to open it. Ask the workspace owner to check your membership."
        }
        var text: String
        if here {
            text = "This is the workspace you are in now."
        } else {
            let restricted = store.access(id) == "restricted"
                || env.session.memberships.first { $0.organizationID == id }?.accessScope == "restricted"
            text = "Open switches to this workspace with your own access, and anything open in the current one closes."
                + (restricted ? " Your access there is limited to the campaigns and mailboxes you were granted." : "")
        }
        if canView(id) {
            text += "\n\nView as client: " + ClientPreviewFlow.explanation(id, session: env.session)
        } else if env.session.activeClientPreview?.orgID == id {
            text += " You are viewing it as a client now; Exit in the bar above gives you your own access again."
        }
        return text
    }

    private func open(_ id: String) {
        // Chosen from here; a reauth retry must not land in a workspace the member has since left.
        action.run({
            try await env.session.switchOrganization(id)
        }, in: env.session.currentOrgID, announce: false)
    }

    /// Checked again as it runs: the same flow, refusals and switch the swipe action uses.
    private func viewAsClient(_ id: String) {
        ClientPreviewFlow.shared.enter(orgID: id, agencyID: store.agencyID, returnTo: .agency, env: env, router: router)
    }
}

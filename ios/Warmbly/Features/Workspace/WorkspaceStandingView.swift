import SwiftUI

/// The workspace's sending posture (`GET organization/current/risk`) and limit usage, read-only.
struct WorkspaceStandingView: View {
    @Environment(AppEnvironment.self) private var env
    /// The shell's status store; absent outside the shell, where this page shows only its own read.
    @Environment(WorkspaceStatusStore.self) private var status: WorkspaceStatusStore?

    var body: some View {
        WorkspaceScreen("Workspace standing", .init("organization/current/risk")) { page, _ in
            let risk = page.root
            Section {
                LabeledContent("Sending") {
                    Label(stateTitle(risk), systemImage: stateSymbol(risk))
                        .foregroundStyle(stateColor(risk))
                }
                if !risk.text("reason").isEmpty {
                    Text(risk.text("reason")).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                }
            } footer: {
                Text(stateDetail(risk))
            }
            managed
            if let status {
                WorkspaceStatusSections(store: status, excluding: [.partnerPaused, .sendingSuspended, .sendingRestricted])
            }
            usage
        }
        .task { refresh() }
        .onChange(of: env.realtime.pulse(for: .settings)) { refresh() }
    }

    private func refresh() {
        if let status { status.refresh(env.session) } else { Task { await env.session.refreshCurrentOrg() } }
    }

    /// A reseller that bills this workspace, as `organization/current` names it; nothing when it has none.
    @ViewBuilder private var managed: some View {
        if let partner = env.session.partnerManaged {
            let note = partner.paused ? WorkspaceStatusStore.partnerNote(partner) : nil
            Section {
                LabeledContent("Billed through", value: partner.brand)
                LabeledContent("Workspace") {
                    Label(partnerStateTitle(partner), systemImage: partner.paused ? "pause.circle.fill" : "checkmark.circle")
                        .foregroundStyle(partner.paused ? (partner.cancelled ? WTheme.negative : WTheme.warning) : WTheme.ink)
                }
                if partner.paused, let reason = partner.suspendedReason, !reason.isEmpty {
                    LabeledContent("Why", value: partnerReasonTitle(reason))
                }
                if let date = partner.deletesAt, partner.cancelled {
                    LabeledContent("Deleted on", value: WorkspaceStatusStore.stamp(date))
                }
            } header: {
                Text("Managed workspace")
            } footer: {
                Text(note?.detail ?? "Plan, payment and balance for this workspace are managed by \(partner.brand).")
            }
        }
    }

    private func partnerStateTitle(_ partner: PartnerManaged) -> String {
        switch partner.state {
        case "active": "Active"
        case "suspended": "Paused, read-only"
        case "cancelled": "Cancelled, read-only"
        default: "Read-only"
        }
    }

    private func partnerReasonTitle(_ reason: String) -> String {
        switch reason {
        case "billing": "Billing"
        case "admin": "Administrative"
        case "reseller": "Paused by the reseller"
        default: reason
        }
    }

    @ViewBuilder private var usage: some View {
        let limits = env.session.currentOrg?.limits
        let counts = env.session.currentOrg?.counts
        Section("Usage") {
            meter("Campaigns", used: counts?.totalCampaigns, limit: limits?.maxCampaigns)
            meter("Active campaigns", used: counts?.activeCampaigns, limit: limits?.maxActiveCampaigns)
            meter("Mailboxes", used: counts?.emailAccounts, limit: limits?.maxEmailAccounts)
            meter("Contacts", used: counts?.totalContacts, limit: limits?.maxContacts)
            meter("Members", used: counts?.totalMembers, limit: limits?.maxTeamMembers)
            meter("Sent today", used: counts?.emailsSentToday, limit: limits?.dailyCampaignLimit)
            // The full limits, storage and increase requests; the same gate as workspace settings.
            if !env.session.restricted {
                NavigationLink {
                    OrganizationLimitsView()
                } label: {
                    Label("Limits and requests", systemImage: "gauge.with.dots.needle.33percent")
                        .frame(minHeight: 44)
                }
            }
        }
        Section {
            LabeledContent("Time zone on this device", value: TimeZone.current.identifier)
        } footer: {
            Text("Campaign schedules use each campaign's own time zone. Limits come from the workspace's plan and are shown here read only.")
        }
    }

    @ViewBuilder private func meter(_ title: String, used: Int?, limit: Int?) -> some View {
        if let used {
            // A limit of zero or below means unlimited.
            if let limit, limit > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(title, value: "\(used.formatted()) of \(limit.formatted())")
                    ProgressView(value: Double(min(used, limit)), total: Double(limit))
                        .tint(used >= limit ? WTheme.negative : Double(used) >= Double(limit) * 0.8 ? WTheme.warning : WTheme.accent)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
            } else {
                LabeledContent(title, value: used.formatted())
            }
        }
    }

    private func stateTitle(_ risk: WorkspaceDocument) -> String {
        switch risk.text("state") {
        case "watch": "Under review"
        case "restricted": "Restricted"
        case "suspended": "Suspended"
        case "trusted": "In good standing"
        default: "Unknown"
        }
    }

    private func stateSymbol(_ risk: WorkspaceDocument) -> String {
        switch risk.text("state") {
        case "watch": "eye"
        case "restricted": "exclamationmark.triangle.fill"
        case "suspended": "xmark.octagon.fill"
        case "trusted": "checkmark.seal.fill"
        default: "questionmark.circle"
        }
    }

    private func stateColor(_ risk: WorkspaceDocument) -> Color {
        switch risk.text("state") {
        case "watch": WTheme.warning
        case "restricted", "suspended": WTheme.negative
        case "trusted": WTheme.positive
        default: WTheme.inkSecondary
        }
    }

    private func stateDetail(_ risk: WorkspaceDocument) -> String {
        // A reseller pause stops sending whatever the review says.
        if let partner = env.session.partnerManaged, partner.paused {
            return "Sending and warmup are stopped while \(partner.brand) has this workspace paused."
        }
        if risk.flag("suspended") { return "Sending is paused for this workspace. Contact support to review it." }
        if risk.flag("restricted") { return "Sending runs at reduced limits while the workspace is reviewed." }
        if risk.text("state") == "watch" { return "Sending is unaffected. Warmbly is watching recent signals more closely." }
        if risk.text("state") != "trusted" { return "The server did not report a sending state for this workspace." }
        return "Sending runs at the workspace's normal limits."
    }
}

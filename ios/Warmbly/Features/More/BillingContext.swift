import SwiftUI

/// Which read-only billing view this member gets here (`settings/billing/page.tsx`), from session state only.
struct BillingContext: Equatable, Hashable {
    enum Kind: Equatable, Hashable {
        /// No Manage billing here, or no workspace is confirmed open.
        case denied
        /// The server said `billing_enabled: false`: no billing surface, no plan or trial.
        case off
        /// A reseller bills the workspace: its explanation and nothing of the workspace's money.
        case partner
        /// A billing manager who is not the owner, or any member of an agency client: the workspace's balance only.
        case balance
        /// The owner of a workspace Warmbly bills: every earlier read-only detail.
        case full
    }

    let kind: Kind
    /// The agency this workspace is a client of; it owns the plan and invoices.
    let agency: String?

    /// `duringSwitch`: the hub keeps its answer while a switch runs; its own reset covers the switch.
    @MainActor init(_ session: SessionStore, duringSwitch: Bool = false) {
        let ready = session.phase == .ready && (duringSwitch || !session.isSwitchingOrganization)
        agency = ready ? session.currentAgency.map { $0.name.isEmpty ? "your agency" : $0.name } : nil
        if !ready || !session.can(.manageBilling) {
            kind = .denied
        } else if session.billingEnabled == false {
            kind = .off
        } else if session.partnerManaged != nil {
            kind = .partner
        } else if session.isOwner, session.currentAgency == nil {
            // `isOwner` is the confirmed owner id, narrowed by any client view; never a role label.
            kind = .full
        } else {
            kind = .balance
        }
    }

    /// Billing pages may open and read; a server without billing has none.
    var allowed: Bool { kind != .denied && kind != .off }
    /// The plan, trial, renewal, discounts and the plan catalogue are read and shown.
    var showsPlan: Bool { kind == .full }
    /// The workspace's own balance, AI spend, activity and spend limits.
    var showsBalance: Bool { kind == .full || kind == .balance }
    /// The invoice list and each invoice's PDF, as on the dashboard's Balance tab: not for an agency client, whose invoices are the agency's.
    var showsInvoices: Bool { kind == .full || (kind == .balance && agency == nil) }
}

import Foundation
import SwiftUI

/// Self-hosted redirects whose DNS is right but visitors do not get, as the dashboard's `RedirectRescue` lists them.
struct RedirectRescueSection: View {
    @Environment(AppEnvironment.self) private var env
    let rows: [WorkspaceDocument]
    let cloud: RedirectCloud
    /// Opens the Cloud review for exactly these rows.
    let reviewCloud: ([WorkspaceDocument]) -> Void
    @State private var hidden: String?

    private var stuck: [WorkspaceDocument] {
        rows.filter { row in
            let redirect = row.object("redirect")
            return !redirect.isEmpty && redirect.text("served_by") != "cloud" && redirect["target_active"] != .bool(false)
                && SendingDomain.redirectBlocked(redirect)
        }
    }

    /// The exact blocked set; a new or fixed domain brings the section back.
    private var key: String { stuck.map { $0.text("domain").lowercased() }.sorted().joined(separator: ",") }

    /// Dismissal is kept per member and workspace.
    private var storageKey: String? {
        env.session.workspaceOwner.map { "warmbly.sendingDomains.redirectRescue.\($0.userID).\($0.orgID)" }
    }

    var body: some View {
        let stuck = self.stuck
        let movable = stuck.filter(DomainStep.rescuable)
        Group {
            if cloud.selfHosted, !stuck.isEmpty, hidden != key {
                Section {
                    Text(explanation(stuck, movable: movable)).font(.subheadline)
                    ForEach(Array(stuck.enumerated()), id: \.offset) { _, row in
                        NavigationLink { SendingDomainDetail(domain: row.text("domain")) } label: {
                            WorkspaceRow(row.text("domain"), reason(row), symbol: "wrench.and.screwdriver", color: WTheme.warning, value: "Fix")
                        }
                        .accessibilityHint("Opens the steps to fix it on your server")
                    }
                    if cloud.choosable && cloud.canServe && !movable.isEmpty && env.session.canAct(.manageEmails) {
                        Button("Review serving \(movable.count == 1 ? "it" : "them") from Warmbly Cloud", systemImage: "cloud") { reviewCloud(movable) }
                            .frame(minHeight: 44)
                    }
                    Button("Hide until this changes", systemImage: "eye.slash") {
                        guard let storageKey else { return }
                        UserDefaults.standard.set(key, forKey: storageKey)
                        hidden = key
                    }
                    .frame(minHeight: 44)
                } header: {
                    Label(stuck.count == 1 ? "A redirect does not reach visitors" : "\(stuck.count) redirects do not reach visitors",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                }
            }
        }
        .task(id: storageKey) { hidden = storageKey.flatMap { UserDefaults.standard.string(forKey: $0) } }
    }

    private func reason(_ row: WorkspaceDocument) -> String {
        let reach = row.object("redirect").object("reach")
        return SendingDomain.reachHint[reach.text("hint")] ?? SendingDomain.reachLabel[reach.text("status")] ?? "Visitors do not get the redirect."
    }

    private func explanation(_ stuck: [WorkspaceDocument], movable: [WorkspaceDocument]) -> String {
        let proxies = stuck.compactMap { RedirectTroubleshoot.proxyNames[$0.object("redirect").object("reach").text("proxy")] }
        let proxy = proxies.count == stuck.count && Set(proxies).count == 1 ? proxies[0] : nil
        var text = (stuck.count == 1 ? "Its DNS is right, but " : "Their DNS is right, but ")
            + (proxy.map { "\($0) on your server answers instead of Warmbly." } ?? "something on your server is in the way.")
            + " Each domain lists the change your server needs."
        if cloud.choosable && cloud.canServe && !movable.isEmpty {
            text += " Warmbly Cloud can serve \(movable.count == 1 ? "it" : "them") instead, with nothing to change on your server."
            if movable.count > cloud.room { text += " It has room for \(cloud.room) more, so you pick which." }
        } else if cloud.choosable && !cloud.canServe {
            text += " " + cloud.cloudHint(current: "instance")
        }
        if movable.count < stuck.count { text += " Cloudflare refusing a domain's records is fixed in DNS, not by moving it." }
        return text
    }
}

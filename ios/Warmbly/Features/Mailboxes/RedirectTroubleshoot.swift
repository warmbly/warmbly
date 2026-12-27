import SwiftUI
import UIKit

/// What to change when a redirect's DNS is right but visitors do not get it, read the way the dashboard's `ReachFix` reads it.
struct RedirectTroubleshoot: View {
    let domain: String
    let redirect: WorkspaceDocument
    /// Whether this is a self-hosted instance, where a proxy in front of Warmbly is the member's own.
    let selfHosted: Bool
    @State private var proxy: Proxy

    enum Proxy: String, CaseIterable, Identifiable {
        case traefik, coolify, dokploy, nginx, caddy
        var id: String { rawValue }
        var label: String { self == .nginx ? "nginx" : rawValue.capitalized }
    }

    static let proxyNames = ["traefik": "Traefik", "nginx": "nginx", "caddy": "Caddy", "apache": "Apache",
                             "cloudflare": "Cloudflare", "iis": "IIS", "litespeed": "LiteSpeed"]

    init(domain: String, redirect: WorkspaceDocument, selfHosted: Bool) {
        self.domain = domain
        self.redirect = redirect
        self.selfHosted = selfHosted
        let found = redirect.object("reach").text("proxy")
        _proxy = State(initialValue: Proxy(rawValue: found == "nginx" || found == "caddy" ? found : "traefik") ?? .traefik)
    }

    private var reach: WorkspaceDocument { redirect.object("reach") }
    private var hint: String { reach.text("hint") }
    private var cloudServed: Bool { redirect.text("served_by") == "cloud" }
    /// The tracking host that already reaches Warmbly; nil when the server did not say, so no snippet invents one.
    private var serveHost: String? { redirect.text("serve_host").isEmpty ? nil : redirect.text("serve_host") }
    private var names: [String] { [domain] + (redirect.flag("include_www") ? ["www.\(domain)"] : []) }

    private func records(_ purposes: [String]) -> [WorkspaceDocument] {
        // Only the name and value to add; the state of the record they replace would mislead.
        redirect.rows("records").filter { purposes.contains($0.text("purpose")) }.map { $0.only(["type", "purpose", "name", "value", "optional"]) }
    }

    /// The explanation, the records to put in place, and whether the proxy steps apply.
    private var plan: (intro: String?, records: [WorkspaceDocument], proxySteps: Bool) {
        let named = Self.proxyNames[reach.text("proxy")]
        let host = serveHost ?? "your tracking host"
        switch hint {
        case "edge_record":
            return ("Cloudflare refuses \(domain) because its A or AAAA records point straight at Cloudflare's own addresses. Delete every A and AAAA record on \(domain), then add these, set to DNS only (grey cloud):",
                    records(["root", "edge"]), false)
        case "edge_inactive":
            let edge = records(["edge"])
            return (edge.isEmpty ? nil : "Cloudflare receives visits to \(domain) but has not activated it yet, because it could not confirm the domain points here. Add this record and it activates within a few minutes:", edge, false)
        default: break
        }
        if cloudServed {
            return ("Warmbly Cloud serves \(domain), but the check did not reach it. Make sure the root records point only at the addresses below, and remove any other A or AAAA record for \(domain).",
                    records(["root"]), false)
        }
        switch hint {
        case "host_header":
            return ("Your proxy sends the visit to Warmbly but replaces the hostname, so Warmbly cannot tell which domain was asked for. Pass the original Host header through.", [], false)
        case "wrong_target":
            return ("Something in front of Warmbly already redirects \(domain) elsewhere: a proxy rule, or forwarding at your domain or DNS provider. Remove that redirect so the visit reaches Warmbly.", [], false)
        case "certificate":
            return ("The redirect works over http, but https://\(domain) has no valid certificate, so browsers warn before it. \(named.map { "\($0) gets" } ?? "Your proxy gets") one once the domain is in its config.", [], true)
        case "no_listener":
            return reach.text("status") == "https_error"
                ? ("Nothing answers on port 443 for \(domain). Open port 443 in your firewall, and make sure your proxy serves the domain.", [], true)
                : ("Nothing answers on port 80 for \(domain). Open port 80 in your firewall; visitors who type the domain without https, and certificate issuance, both need it.", [], false)
        default:
            return (named.map { "\($0) on your server answered instead of Warmbly. It only serves the hostnames it was set up with, so add \(domain) next to \(host), which already reaches Warmbly." }
                    ?? "Something in front of Warmbly answered instead, usually a proxy such as Traefik, nginx or Caddy, or a hosting panel. Add \(domain) wherever \(host) is set up, since that one already reaches Warmbly.",
                    [], true)
        }
    }

    var body: some View {
        let plan = self.plan
        Section {
            if let intro = plan.intro { Text(intro).font(.subheadline) }
            if let detail = reach.text("detail").nilIfEmpty { Text(detail).font(.footnote).foregroundStyle(WTheme.inkSecondary) }
            if let found = Self.proxyNames[reach.text("proxy")] { LabeledContent("Answered by", value: found) }
            ForEach(Array(plan.records.enumerated()), id: \.offset) { _, record in DomainDNSRecordRow(record: record) }
            if hint == "host_header" && !cloudServed && selfHosted { RedirectSnippet(code: "proxy_set_header Host $host;") }
            if plan.proxySteps && selfHosted {
                Picker("Your proxy", selection: $proxy) {
                    ForEach(Proxy.allCases) { Text($0.label).tag($0) }
                }
                if reach.text("proxy") == "traefik" && [.traefik, .coolify, .dokploy].contains(proxy) {
                    Text("Coolify and Dokploy run Traefik underneath, so pick yours if you use one.").font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(index + 1). \(step.text)").font(.subheadline)
                        if let code = step.code { RedirectSnippet(code: code) }
                    }
                    .padding(.vertical, 2)
                }
            } else if plan.proxySteps {
                Text("Warmbly's own servers answer for this domain, so nothing needs changing at a proxy of yours. Check that the domain's root records match the ones listed above, then check again.")
                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            }
        } header: {
            Text("How to fix it")
        } footer: {
            Text("After changing it, check DNS again. Warmbly also checks by itself every 10 minutes.")
        }
    }

    private struct Step {
        var text: String
        var code: String?
    }

    /// Steps for the picked proxy; a snippet that would need the tracking host is left out when the server did not name it.
    private var steps: [Step] {
        let hosts = (serveHost.map { [$0] } ?? []) + names
        let where_ = serveHost.map { "the one that has \($0)" } ?? "the one that serves your tracking host"
        switch proxy {
        case .traefik:
            return [Step(text: "Find the router rule for your tracking host, usually a label on the tracking container (\(where_)), and add the domain to it:",
                         code: hosts.map { "Host(`\($0)`)" }.joined(separator: " || ")),
                    Step(text: "Apply it with docker compose up -d. The router's certificate resolver gets the certificates.")]
        case .coolify:
            return [Step(text: "Open your Warmbly resource and the service whose Domains field has your tracking host (\(where_)). Add the domain to that field:",
                         code: hosts.map { "https://\($0)" }.joined(separator: ",")),
                    Step(text: "Save and redeploy. Coolify gets the certificates.")]
        case .dokploy:
            return [Step(text: "Open your Warmbly compose project and go to Domains.")]
                + names.map { Step(text: "Add a domain: host \($0), service tracking, port 3000, HTTPS on with Let's Encrypt.") }
                + [Step(text: "Deploy.")]
        case .nginx:
            return [Step(text: "In the server block that proxies your tracking host (\(where_)), add the domain to its names:",
                         code: "server_name \(hosts.joined(separator: " "));"),
                    Step(text: "Keep the original hostname on the way to Warmbly, then get a certificate and reload nginx:",
                         code: "proxy_set_header Host $host;\ncertbot --nginx \(names.map { "-d \($0)" }.joined(separator: " "))")]
        case .caddy:
            return [Step(text: "Add the domain to the site block for your tracking host (\(where_)):", code: "\(hosts.joined(separator: ", ")) {"),
                    Step(text: "Reload Caddy. It gets the certificates by itself.")]
        }
    }
}

/// A copyable configuration line.
private struct RedirectSnippet: View {
    let code: String

    var body: some View {
        HStack(alignment: .top) {
            Text(code).font(.footnote.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button("Copy snippet", systemImage: "doc.on.doc") { UIPasteboard.general.string = code }
                .labelStyle(.iconOnly).buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
        }
        .padding(.horizontal, 10)
        .background(WTheme.inkSecondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

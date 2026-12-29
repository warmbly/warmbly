import Foundation

/// One domain's own choices in a bulk setup; nil follows the shared choice.
struct DomainBulkChoice: Equatable {
    var track: Bool?
    var host: String?
    var redirect: Bool?
    var url: String?
    /// "instance" or "cloud"; only offered to a linked self-host's administrator.
    var server: String?

    var isEmpty: Bool { self == DomainBulkChoice() }
}

/// The shared choices every selected domain follows unless it has its own.
struct DomainBulkShared: Equatable {
    var track = true
    var label = "link"
    /// Also replace verified tracking hosts already in use.
    var replaceLive = false
    var redirect = false
    var url = ""
    /// nil keeps each existing redirect's server and puts new ones on the default.
    var server: String?
}

/// What one selected domain gets, resolved from the shared and its own choices.
struct DomainBulkItem: Identifiable, Equatable {
    let domain: String
    let row: WorkspaceDocument
    var id: String { domain }

    var track: Bool
    var host: String
    var redirect: Bool
    var url: String
    /// "" omits served_by: a vendor forwards it, or nobody here may choose.
    var server: String
    var customized: Bool

    var hostProblem: String?
    var urlProblem: String?
    var serverProblem: String?

    var currentHost: String { row.rows("tracking_domains").first?.text("host") ?? "" }
    var liveHost: Bool { SendingDomain.trackingState(row) == "live" }
    var currentRedirect: WorkspaceDocument { row.object("redirect") }
    var currentServer: String { currentRedirect.isEmpty ? "" : currentRedirect.text("served_by", "instance") }
    var vendorName: String { SendingDomain.vendor(row).workspaceLabel }
    var vendorCNAME: Bool { SendingDomain.vendorCanCNAME(row.object("vendor_domain")) }
    var vendorForwards: Bool { row.object("vendor_domain").flag("can_forward") }
    var vendorReviewed: Bool { row.object("vendor_domain").flag("forwarding_reviewed") }

    var problems: [String] { [hostProblem, urlProblem, serverProblem].compactMap { $0 } }
    var needsAttention: Bool { !problems.isEmpty }
    var active: Bool { track || redirect }

    /// A verified host its mailboxes use today that this run swaps out.
    var replacesLiveHost: Bool { track && liveHost && host != currentHost.lowercased() }
    /// A verified redirect whose root records change because it changes server.
    var movesLiveRedirect: Bool {
        redirect && !vendorForwards && !server.isEmpty && currentRedirect.flag("verified") && server != currentServer
    }
    var changesLiveTarget: Bool {
        redirect && currentRedirect.flag("verified") && DomainBulk.sameURL(currentRedirect.text("target_url"), url) == false
    }
    /// The bulk route always includes www, so a redirect without it gains it.
    var turnsOnWWW: Bool { redirect && !vendorForwards && !currentRedirect.isEmpty && !currentRedirect.flag("include_www") }
    /// A self-served redirect that newly lands on Warmbly Cloud and takes one of its places.
    var takesCloudPlace: Bool { redirect && !vendorForwards && server == "cloud" && currentServer != "cloud" }

    var summary: String {
        var parts: [String] = []
        if track { parts.append(host.isEmpty ? "No tracking host" : host) }
        if redirect { parts.append("→ " + SendingDomain.short(url)) }
        return parts.isEmpty ? "Nothing to change" : parts.joined(separator: " · ")
    }
}

enum DomainBulk {
    /// Domains per request, as the web dashboard sends them; the server takes at most 100.
    static let chunk = 25

    /// One DNS label of 1 to 63 characters, as the server checks the subdomain.
    static func labelProblem(_ raw: String) -> String? {
        let label = raw.trimmedField.lowercased()
        if label.isEmpty { return "Enter the subdomain to use, like link." }
        if label.count > 63 { return "A subdomain is at most 63 characters." }
        if label.range(of: "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", options: .regularExpression) == nil {
            return "Use one plain word of letters, digits or dashes, like link."
        }
        return nil
    }

    /// The URL the server would store: https added when no scheme was typed.
    static func normalizedURL(_ raw: String) -> String {
        let text = raw.trimmedField
        return text.isEmpty || text.contains("://") ? text : "https://" + text
    }

    static func sameURL(_ a: String, _ b: String) -> Bool {
        SendingDomain.short(normalizedURL(a)).lowercased() == SendingDomain.short(normalizedURL(b)).lowercased()
    }

    /// Every selected domain's resolved values and problems.
    static func items(rows: [WorkspaceDocument], shared: DomainBulkShared, own: [String: DomainBulkChoice], cloud: RedirectCloud) -> [DomainBulkItem] {
        let base = shared.label.trimmedField.lowercased()
        var cloudLeft = cloud.room
        return rows.map { row in
            let domain = row.text("domain").lowercased()
            let choice = own[domain] ?? DomainBulkChoice()
            let live = SendingDomain.trackingState(row) == "live"
            let keep = live && !shared.replaceLive
            let current = row.rows("tracking_domains").first?.text("host").lowercased() ?? ""
            let track = choice.track ?? (shared.track && !keep)
            let host = (choice.host ?? (keep ? current : "\(base).\(domain)")).trimmedField.lowercased()
            let redirect = choice.redirect ?? shared.redirect
            let url = normalizedURL(choice.url ?? shared.url)
            let redirectDoc = row.object("redirect")
            let currentServer = redirectDoc.isEmpty ? "" : redirectDoc.text("served_by", "instance")
            let forwards = row.object("vendor_domain").flag("can_forward")

            var server = ""
            var serverProblem: String?
            if redirect && !forwards && cloud.choosable {
                server = choice.server ?? shared.server ?? (currentServer.isEmpty ? cloud.defaultServer : currentServer)
                if server == "cloud" && currentServer != "cloud" {
                    // Never flipped quietly: a Cloud pick Cloud cannot take is shown as this row's problem.
                    if !cloud.open(current: currentServer) {
                        serverProblem = cloud.cloudHint(current: currentServer)
                    } else if cloudLeft <= 0 {
                        serverProblem = "Warmbly Cloud has no room left for this redirect. Serve it from this server or leave its redirect off."
                    } else {
                        cloudLeft -= 1
                    }
                }
            }

            var hostProblem: String?
            if track {
                if choice.host == nil && !keep, let problem = labelProblem(base) {
                    hostProblem = "Tracking subdomain: " + problem
                } else {
                    hostProblem = SendingDomain.trackingHostProblem(host, domain: domain)
                }
            }
            let urlProblem = redirect ? SendingDomain.redirectTargetProblem(url, domain: domain) : nil

            return DomainBulkItem(domain: domain, row: row, track: track, host: host, redirect: redirect, url: url,
                                  server: server, customized: !choice.isEmpty,
                                  hostProblem: hostProblem, urlProblem: urlProblem, serverProblem: serverProblem)
        }
    }

    /// The requests a confirmed plan sends: tracking first, then redirects grouped by server, each in chunks.
    static func jobs(_ items: [DomainBulkItem], parts: Set<DomainBulkPart.Kind> = [.tracking, .redirect]) -> [DomainBulkJob] {
        var out: [DomainBulkJob] = []
        if parts.contains(.tracking) {
            let tracked = items.filter(\.track)
            for start in stride(from: 0, to: tracked.count, by: chunk) {
                let part = Array(tracked[start ..< min(start + chunk, tracked.count)])
                out.append(DomainBulkJob(kind: .tracking, server: "", values: part.map { ($0.domain, $0.host) }))
            }
        }
        if parts.contains(.redirect) {
            var groups: [(server: String, items: [DomainBulkItem])] = []
            for item in items where item.redirect {
                if let index = groups.firstIndex(where: { $0.server == item.server }) { groups[index].items.append(item) }
                else { groups.append((server: item.server, items: [item])) }
            }
            for group in groups {
                for start in stride(from: 0, to: group.items.count, by: chunk) {
                    let part = Array(group.items[start ..< min(start + chunk, group.items.count)])
                    out.append(DomainBulkJob(kind: .redirect, server: group.server, values: part.map { ($0.domain, $0.url) }))
                }
            }
        }
        return out
    }
}

/// One request: one kind of change for up to `DomainBulk.chunk` domains on one server.
struct DomainBulkJob: Identifiable {
    let id = UUID()
    let kind: DomainBulkPart.Kind
    /// served_by, or "" to leave it out.
    let server: String
    /// Domain and the exact host or URL it gets.
    let values: [(String, String)]

    var domains: [String] { values.map(\.0) }

    var body: WorkspaceDocument {
        var map: WorkspaceDocument = [:]
        for (domain, value) in values { map[domain] = .string(value) }
        var fields: WorkspaceDocument = ["domains": .strings(domains)]
        fields[kind == .tracking ? "tracking_hosts" : "redirect_urls"] = .object(map)
        if !server.isEmpty { fields["served_by"] = .string(server) }
        return fields
    }
}

/// What happened to one part (tracking or redirect) of one domain.
struct DomainBulkPart: Equatable {
    enum Kind: String, Hashable { case tracking, redirect }

    enum State: Equatable {
        /// The server answered for this row with no error.
        case applied
        /// The server refused this row, or the whole request before running it; nothing changed.
        case refused
        /// No answer for this row (timeout, dropped connection, missing row): it may or may not have changed.
        case unknown
        /// Never sent, because the run stopped first.
        case notSent
    }

    let kind: Kind
    /// The host or URL that was asked for.
    let asked: String
    let server: String
    var state: State
    var result: WorkspaceDocument = [:]
    var message = ""
    /// The re-read after the run shows the asked value in place.
    var confirmedByReread = false

    var retryable: Bool { state != .applied && !confirmedByReread }

    /// Vendor, DNS required, pending review or verified, for an applied part.
    var status: String {
        switch state {
        case .refused: return "Refused"
        case .notSent: return "Not sent"
        case .unknown: return confirmedByReread ? "In place after re-check" : "Not confirmed"
        case .applied:
            if result.flag("reviewed") { return "Pending vendor review" }
            if result.flag("verified") { return "Verified" }
            if result.text("via") == "vendor" { return kind == .tracking ? "Vendor added, waiting for DNS" : "Vendor forwarding" }
            return result.text("via") == "cloud" ? "DNS required for Warmbly Cloud" : "DNS required"
        }
    }
}

/// Both parts of one domain, merged across requests.
struct DomainBulkOutcome: Identifiable, Equatable {
    let domain: String
    var tracking: DomainBulkPart?
    var redirect: DomainBulkPart?
    var id: String { domain }

    var parts: [DomainBulkPart] { [tracking, redirect].compactMap { $0 } }
    var failed: Bool { parts.contains { $0.retryable } }
    var unconfirmed: Bool { parts.contains { $0.state == .unknown && !$0.confirmedByReread } }

    subscript(kind: DomainBulkPart.Kind) -> DomainBulkPart? {
        get { kind == .tracking ? tracking : redirect }
        set { if kind == .tracking { tracking = newValue } else { redirect = newValue } }
    }
}

import Foundation
import SwiftUI

// Per-domain tracking host and root redirect for an import: one shared choice, overridable per domain.

/// What an import knows about one domain it may set up.
struct ImportDomainInfo: Equatable, Sendable, Identifiable {
    struct Tracking: Equatable, Sendable {
        var host: String
        /// active, found or suggested.
        var status: String
        var cnameTarget: String
    }

    struct Redirect: Equatable, Sendable {
        var targetURL: String
        var verified: Bool
    }

    /// The inbox vendor account holding the domain, with what its API can do for it.
    struct Vendor: Equatable, Sendable {
        var vendor: String
        var canForward: Bool
        var forwardingReviewed: Bool
        var writesCNAME: Bool
    }

    var domain: String
    var mailHost: String?
    /// Nil when tracking is off on the instance, or the domain has no suggestion.
    var tracking: Tracking?
    var trackingLoading = false
    var redirect: Redirect?
    var vendor: Vendor?

    var id: String { domain }

    /// Hosts whose domain belongs to the provider, so nobody here can add its DNS.
    static let sharedHosts: Set<String> = ["gmail", "outlook", "yahoo", "aol", "icloud", "gmx", "yandex", "proton"]

    var offersChoices: Bool { !SendingDomain.noDNSControl(domain) && !Self.sharedHosts.contains(mailHost ?? "") }

    /// A working host stays; a new one takes the chosen subdomain.
    func host(label: String?) -> String {
        guard let tracking else { return "" }
        if tracking.status != "suggested" { return tracking.host }
        let word = (label ?? "").trimmedField.lowercased()
        return (word.isEmpty ? ImportDomainPicks.defaultLabel : word) + "." + domain
    }

    /// Anything but the host already found working still needs its CNAME.
    func needsRecord(_ host: String) -> Bool {
        tracking?.status == "suggested" || host != tracking?.host
    }

    var vendorName: String { vendor.map { MailboxSourceText.vendorName($0.vendor) } ?? "" }
}

/// One domain's own changes; anything unset follows the shared choice.
struct ImportDomainPick: Equatable, Sendable {
    var track: Bool?
    var host: String?
    var redirect: Bool?
    var url: String?

    var isEmpty: Bool { self == Self() }
}

/// The shared choice for every domain plus each domain's own changes.
struct ImportDomainPicks: Equatable, Sendable {
    static let defaultLabel = "link"

    var track: Bool?
    var label: String?
    var redirect: Bool?
    var url: String?
    var each: [String: ImportDomainPick] = [:]

    var touched: Bool { self != Self() }

    struct Effective: Equatable {
        var track: Bool
        var host: String
        var redirect: Bool
        var url: String
    }

    func effective(_ info: ImportDomainInfo) -> Effective {
        let own = each[info.domain]
        // On unless turned off: a host is saved before its DNS exists and links keep the shared host until it resolves.
        let track = info.tracking != nil && (own?.track ?? self.track ?? true)
        let host = (own?.host ?? info.host(label: label)).trimmedField.lowercased()
        let redirect = own?.redirect ?? self.redirect ?? false
        let url = own?.url ?? (self.redirect == true ? self.url : nil) ?? info.redirect?.targetURL ?? ""
        return Effective(track: track, host: host, redirect: redirect, url: url)
    }

    /// The maps the import sends; a domain that offers no choice is never in them.
    func options(_ infos: [ImportDomainInfo]) -> MailboxImportDomainChoices {
        var out = MailboxImportDomainChoices()
        for info in infos where info.offersChoices {
            let e = effective(info)
            if e.track, !e.host.isEmpty { out.trackingDomains[info.domain] = e.host }
            let target = e.url.trimmedField
            if e.redirect, !target.isEmpty { out.redirects[info.domain] = target }
        }
        return out
    }

    /// Why these choices can't be sent, or nil.
    func issue(_ infos: [ImportDomainInfo]) -> String? {
        let usable = infos.filter(\.offersChoices)
        guard !usable.isEmpty else { return nil }
        if usable.contains(where: \.trackingLoading) { return "Still reading each domain's tracking host." }
        let newHosts = usable.contains { $0.tracking?.status == "suggested" && each[$0.domain]?.host == nil && effective($0).track }
        if newHosts, let problem = DomainBulk.labelProblem(label ?? Self.defaultLabel) { return "Tracking subdomain: " + problem }
        if redirect == true, let problem = SendingDomain.redirectTargetProblem(url ?? "", domain: "") {
            return "Redirect for every domain: " + problem
        }
        for info in usable {
            let e = effective(info)
            if e.track, each[info.domain]?.host != nil, let problem = SendingDomain.trackingHostProblem(e.host, domain: info.domain) {
                return "\(info.domain): \(problem)"
            }
            if e.redirect, let problem = SendingDomain.redirectTargetProblem(e.url, domain: info.domain) {
                return "\(info.domain): \(problem) Or turn its redirect off."
            }
        }
        return nil
    }

    /// Domains left with DNS to add: a redirect not live yet, or a tracking host still to point.
    func dnsFollowUps(_ infos: [ImportDomainInfo]) -> Int {
        infos.filter(\.offersChoices).filter { info in
            let e = effective(info)
            let liveRedirect = info.redirect.map { $0.verified && DomainBulk.sameURL($0.targetURL, e.url) } ?? false
            let redirectDNS = e.redirect && info.vendor?.canForward != true && !liveRedirect
            let trackDNS = e.track && info.needsRecord(e.host) && info.vendor?.writesCNAME != true
            return redirectDNS || trackDNS
        }.count
    }

    /// Drops what was chosen for a domain no longer in the import.
    mutating func keep(only domains: Set<String>) {
        each = each.filter { domains.contains($0.key) }
    }

    mutating func set(_ domain: String, _ change: (inout ImportDomainPick) -> Void) {
        var own = each[domain] ?? ImportDomainPick()
        change(&own)
        each[domain] = own.isEmpty ? nil : own
    }

    /// What the confirmation states the import does to the domains, one sentence each.
    func summary(_ infos: [ImportDomainInfo], capped: Int = 0) -> [String] {
        let usable = infos.filter(\.offersChoices)
        guard !usable.isEmpty else { return [] }
        var lines: [String] = []
        let tracked = usable.filter { effective($0).track && !effective($0).host.isEmpty }
        if !tracked.isEmpty {
            let new = tracked.filter { $0.needsRecord(effective($0).host) }
            let byVendor = new.filter { $0.vendor?.writesCNAME == true }
            var text = "Tracking host on \(Self.count(tracked.count, "domain")), like \(effective(tracked[0]).host)."
            if !byVendor.isEmpty { text += " \(byVendor[0].vendorName) adds the CNAME for \(byVendor.count)." }
            let left = new.count - byVendor.count
            if left > 0 { text += " \(left) \(left == 1 ? "needs a CNAME" : "need a CNAME") you add after the import; links use the shared host until it resolves." }
            if new.count < tracked.count { text += " A host already working stays as it is." }
            lines.append(text)
        }
        let redirected = usable.filter { effective($0).redirect && !effective($0).url.trimmedField.isEmpty }
        if !redirected.isEmpty {
            let targets = Set(redirected.map { SendingDomain.short(DomainBulk.normalizedURL(effective($0).url)).lowercased() })
            var text = "Root redirect on \(Self.count(redirected.count, "domain")) to " + (targets.count == 1 ? targets.first! : "\(targets.count) websites") + "."
            let forwarded = redirected.filter { $0.vendor?.canForward == true }
            if !forwarded.isEmpty {
                text += " \(forwarded[0].vendorName) forwards \(forwarded.count) with no DNS to add"
                text += forwarded.contains { $0.vendor?.forwardingReviewed == true } ? "; its staff apply some by hand, later." : "."
            }
            let dns = redirected.count - forwarded.count
            if dns > 0 { text += " \(dns) \(dns == 1 ? "needs" : "need") DNS records you add after the import." }
            lines.append(text)
        }
        let own = usable.filter { !(each[$0.domain]?.isEmpty ?? true) }.count
        if own > 0, own < usable.count {
            lines.append("\(Self.count(own, "domain")) \(own == 1 ? "has its" : "have their") own choice; the other \(usable.count - own) follow the choice for every domain.")
        }
        if !tracked.isEmpty, track == nil, own == 0 { lines.append("Tracking is the suggested default; turn it off under Domains to keep the shared host.") }
        if tracked.isEmpty && redirected.isEmpty { lines.append("No tracking host or redirect is set on any domain.") }
        if capped > 0 { lines.append("\(Self.count(capped, "more domain")) \(capped == 1 ? "gets" : "get") no choice here; set them up in Sending domains later.") }
        return lines
    }

    static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
}


/// What is left to do once an import with domain choices is accepted. Nothing is claimed live here.
enum MailboxImportFollowUp {
    static func text(_ chosen: MailboxImportDomainChoices, dnsLeft: Int) -> String? {
        guard !chosen.trackingDomains.isEmpty || !chosen.redirects.isEmpty else { return nil }
        var text = "The tracking hosts and redirects you picked are applied as each mailbox connects, and switch on once their DNS checks pass."
        if dnsLeft > 0 {
            text += " \(ImportDomainPicks.count(dnsLeft, "domain")) \(dnsLeft == 1 ? "needs" : "need") records you add; Sending domains lists each one and checks it."
        }
        return text
    }
}

import Foundation
import SwiftUI

/// The domains of one import and what was chosen for them, bound to one member, workspace and source.
@MainActor @Observable
final class ImportDomainChoiceModel {
    /// Each suggestion probes DNS, so only this many domains get choices, as on the web.
    static let maxDomains = 50

    /// What a domain's tracking suggestion said.
    struct Suggested: Sendable {
        var tracking: ImportDomainInfo.Tracking?
        var vendor: ImportDomainInfo.Vendor?
    }

    private(set) var infos: [ImportDomainInfo] = []
    /// Domains past the ones offered, which get no choice here.
    private(set) var capped = 0
    /// Suggestions that could not be read; those domains import with no tracking host unless read again.
    private(set) var unread = 0
    var picks = ImportDomainPicks()
    private(set) var owner: WorkspaceOwner?
    private(set) var source = ""

    @ObservationIgnored private var suggestions: [String: Suggested] = [:]
    @ObservationIgnored private var failed: Set<String> = []
    @ObservationIgnored private var listed: [String: ImportDomainInfo]?
    @ObservationIgnored private var generation = 0
    /// The website most of the workspace's sending domains already send visitors to, as the dashboard offers it.
    private var website = ""
    /// What was put in the shared redirect from `website`; shown until the member changes it.
    private(set) var seededURL: String?
    @ObservationIgnored private var websiteRead = false

    var usable: [ImportDomainInfo] { infos.filter(\.offersChoices) }
    var issue: String? { picks.issue(infos) }
    var options: MailboxImportDomainChoices { picks.options(infos) }
    var summary: [String] { picks.summary(infos, capped: capped) }
    var dnsFollowUps: Int { picks.dnsFollowUps(infos) }

    /// Another member, workspace or source starts again with nothing chosen.
    private func bind(_ next: WorkspaceOwner?, source key: String) {
        guard next != owner || key != source else { return }
        if next != owner {
            // The suggestion is the workspace's, so another source in it keeps it and nothing is read again.
            website = ""
            websiteRead = false
        }
        owner = next
        source = key
        reset()
    }

    func reset() {
        generation += 1
        infos = []
        capped = 0
        unread = 0
        picks = ImportDomainPicks()
        suggestions = [:]
        failed = []
        listed = nil
        seededURL = nil
    }

    /// Whether the choices on screen answer exactly these picks' domains, all read, for this member, workspace and source.
    func covers(_ domains: [String], owner next: WorkspaceOwner?, source key: String) -> Bool {
        let shown = Array(Self.wanted(domains).prefix(Self.maxDomains))
        guard !shown.isEmpty else { return true }
        return next != nil && next == owner && key == source && infos.map(\.domain) == shown && !infos.contains(where: \.trackingLoading)
    }

    private static func wanted(_ domains: [String]) -> [String] {
        Set(domains.map { $0.trimmedField.lowercased() }.filter { !$0.isEmpty && !SendingDomain.noDNSControl($0) }).sorted()
    }

    /// `website` when it is a usable target for every domain here: never one of them, its www or a subdomain.
    var suggestedWebsite: String? {
        let url = website.trimmedField
        guard !url.isEmpty, SendingDomain.redirectTargetProblem(url, domain: "") == nil,
              let host = URL(string: DomainBulk.normalizedURL(url))?.host()?.lowercased() else { return nil }
        let own = usable.contains { info in
            host == info.domain || host.hasSuffix("." + info.domain) || SendingDomain.redirectTargetProblem(url, domain: info.domain) != nil
        }
        return own ? nil : url
    }

    /// Turns the shared redirect on or off. Turned on with nothing typed, it starts from the suggested website; an edit or a cleared field stays.
    func setSharedRedirect(_ on: Bool) {
        picks.redirect = on
        seedWebsite()
    }

    private func seedWebsite() {
        guard picks.redirect == true, picks.url == nil, let suggestion = suggestedWebsite else { return }
        picks.url = suggestion
        seededURL = suggestion
    }

    /// Reads the workspace's sending domains once, only for the suggestion; a failure leaves the field as it is.
    func readWebsite(api: APIClient) async {
        guard !websiteRead, let current = owner else { return }
        websiteRead = true
        let key = source
        guard let read = await Self.sendingDomains(api, owner: current) else {
            if owner == current, source == key { websiteRead = false }
            return
        }
        guard owner == current, source == key, !Task.isCancelled else { return }
        website = read.website
        seedWebsite()
    }

    /// A file preview's domains, as the server read them. `source` names the reviewed input.
    func adopt(_ domains: [MailboxImportPreview.Domain], owner next: WorkspaceOwner?, source key: String) {
        bind(next, source: key)
        generation += 1
        let offered: [ImportDomainInfo] = domains.map { (d: MailboxImportPreview.Domain) -> ImportDomainInfo in
            var info = ImportDomainInfo(domain: d.domain.lowercased(), mailHost: d.mailHost)
            if let t = d.tracking { info.tracking = ImportDomainInfo.Tracking(host: t.host, status: t.status ?? "suggested", cnameTarget: t.cnameTarget ?? "") }
            if let r = d.redirect { info.redirect = ImportDomainInfo.Redirect(targetURL: r.targetURL ?? "", verified: r.verified ?? false) }
            if let v = d.vendorDomain { info.vendor = Self.vendor(v) }
            return info
        }.filter(\.offersChoices)
        infos = Array(offered.prefix(Self.maxDomains))
        capped = max(0, offered.count - Self.maxDomains)
        unread = 0
        picks.keep(only: Set(infos.map(\.domain)))
    }

    /// The picked mailboxes' domains for a grant or vendor import; each suggestion is read once per source.
    func load(_ domains: [String], owner next: WorkspaceOwner?, source key: String, api: APIClient) async {
        bind(next, source: key)
        guard let next else { return }
        let wanted = Self.wanted(domains)
        let shown = Array(wanted.prefix(Self.maxDomains))
        capped = max(0, wanted.count - shown.count)
        picks.keep(only: Set(shown))
        generation += 1
        let ticket = generation
        infos = shown.map { info($0) }
        let missing = shown.filter { suggestions[$0] == nil }
        if listed == nil, !shown.isEmpty {
            let read = await Self.sendingDomains(api, owner: next)
            guard ticket == generation, owner == next else { return }
            listed = read?.rows ?? [:]
            if let read {
                website = read.website
                websiteRead = true
            }
            infos = shown.map { info($0) }
            seedWebsite()
        }
        guard !missing.isEmpty else { return }
        let read = await Self.suggestions(missing, api: api, owner: next)
        guard ticket == generation, owner == next, !Task.isCancelled else { return }
        for (domain, result) in read {
            if let result { suggestions[domain] = result } else { failed.insert(domain); suggestions[domain] = Suggested() }
        }
        infos = shown.map { info($0) }
        unread = shown.filter(failed.contains).count
    }

    /// Reads the suggestions that failed again.
    func retry(_ domains: [String], api: APIClient) async {
        for domain in failed { suggestions[domain] = nil }
        failed = []
        await load(domains, owner: owner, source: source, api: api)
    }

    private func info(_ domain: String) -> ImportDomainInfo {
        let row = listed?[domain]
        let suggestion = suggestions[domain]
        return ImportDomainInfo(domain: domain, mailHost: nil, tracking: suggestion?.tracking, trackingLoading: suggestion == nil,
                                redirect: row?.redirect, vendor: suggestion?.vendor ?? row?.vendor)
    }

    // MARK: Network

    private struct Suggestion: Decodable, Sendable {
        var host: String
        var status: String?
        var cnameTarget: String?
        var vendorDomain: MailboxImportVendorDomain?

        enum CodingKeys: String, CodingKey {
            case host, status
            case cnameTarget = "cname_target"
            case vendorDomain = "vendor_domain"
        }
    }

    private struct DomainRow: Decodable, Sendable {
        var domain: String
        var redirect: MailboxImportPreview.Redirect?
        var vendorDomain: MailboxImportVendorDomain?

        enum CodingKeys: String, CodingKey {
            case domain, redirect
            case vendorDomain = "vendor_domain"
        }
    }

    private struct DomainPage: Decodable, Sendable { var data: [DomainRow] }

    nonisolated private static func vendor(_ v: MailboxImportVendorDomain) -> ImportDomainInfo.Vendor {
        .init(vendor: v.vendor, canForward: v.canForward ?? false, forwardingReviewed: v.forwardingReviewed ?? false,
              writesCNAME: (v.canDNS ?? false) && (v.dnsTypes ?? []).contains { $0.uppercased() == "CNAME" })
    }

    /// Each domain's suggestion; nil marks one that could not be read.
    nonisolated private static func suggestions(_ domains: [String], api: APIClient, owner: WorkspaceOwner) async -> [(String, Suggested?)] {
        await withTaskGroup(of: (String, Suggested?).self) { group in
            var out: [(String, Suggested?)] = []
            var queue = domains[...]
            // A few at a time: each one probes DNS on the server.
            for _ in 0 ..< min(6, queue.count) {
                let domain = queue.removeFirst()
                group.addTask { (domain, await read(domain, api: api, owner: owner)) }
            }
            while let next = await group.next() {
                out.append(next)
                if let domain = queue.popFirst() { group.addTask { (domain, await read(domain, api: api, owner: owner)) } }
            }
            return out
        }
    }

    nonisolated private static func read(_ domain: String, api: APIClient, owner: WorkspaceOwner) async -> Suggested? {
        do {
            let s: Suggestion = try await WorkspaceContext.$owner.withValue(owner) {
                try await api.get("emails/domains/\(domain)/tracking-suggestion")
            }
            return Suggested(tracking: .init(host: s.host, status: s.status ?? "suggested", cnameTarget: s.cnameTarget ?? ""),
                             vendor: s.vendorDomain.map(vendor))
        } catch let error as APIError where ["tracking_host_not_configured", "sending_domain_not_in_workspace"].contains(error.code ?? "") {
            // Tracking is off here, or the domain is new to the workspace: no host to offer yet.
            return Suggested()
        } catch {
            return nil
        }
    }

    /// The workspace's sending domains, and the website most of them send visitors to; nil when they couldn't be read.
    nonisolated private static func sendingDomains(_ api: APIClient, owner: WorkspaceOwner) async -> (rows: [String: ImportDomainInfo], website: String)? {
        let page: DomainPage
        do {
            page = try await WorkspaceContext.$owner.withValue(owner) { try await api.get("emails/domains") }
        } catch {
            return nil
        }
        var out: [String: ImportDomainInfo] = [:]
        var counts: [String: Int] = [:]
        for row in page.data {
            let url = (row.redirect?.targetURL).flatMap { $0.isEmpty ? nil : $0 } ?? row.vendorDomain?.forwarding ?? ""
            if !url.isEmpty { counts[url, default: 0] += 1 }
            let key = row.domain.lowercased()
            var info = ImportDomainInfo(domain: key)
            if let r = row.redirect { info.redirect = ImportDomainInfo.Redirect(targetURL: r.targetURL ?? "", verified: r.verified ?? false) }
            if let v = row.vendorDomain { info.vendor = vendor(v) }
            out[key] = info
        }
        // Most used first; a tie goes to the alphabetically first, as `DomainBulkSetupView.commonWebsite` picks.
        let website = counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key ?? ""
        return (out, website)
    }
}

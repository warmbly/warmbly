import SwiftUI
import MapKit

// MARK: - Statuses

/// A lead's prospecting status (models.LeadStatus).
enum LeadStatus: String, CaseIterable, Identifiable {
    case new, saved, contacted, dismissed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .new: "New"
        case .saved: "Saved"
        case .contacted: "Contacted"
        case .dismissed: "Dismissed"
        }
    }

    var symbol: String {
        switch self {
        case .new: "sparkle"
        case .saved: "bookmark.fill"
        case .contacted: "paperplane.fill"
        case .dismissed: "eye.slash"
        }
    }

    var color: Color {
        switch self {
        case .new: WTheme.accentDeep
        case .saved: .purple
        case .contacted: WTheme.positive
        case .dismissed: WTheme.inkTertiary
        }
    }

    static func of(_ lead: WorkspaceDocument) -> LeadStatus { LeadStatus(rawValue: lead.text("status")) ?? .new }
}

/// How far reading a lead's website got (models.LeadEnrichmentStatus).
enum LeadEnrichment: String, CaseIterable, Identifiable {
    case none, queued, done, noWebsite = "no_website", failed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: "Not enriched"
        case .queued: "Queued"
        case .done: "Enriched"
        case .noWebsite: "No website"
        case .failed: "Couldn't read"
        }
    }

    var color: Color {
        switch self {
        case .none: WTheme.inkTertiary
        case .queued: WTheme.accentDeep
        case .done: WTheme.positive
        case .noWebsite: WTheme.inkSecondary
        case .failed: WTheme.warning
        }
    }
}

// MARK: - Filter

/// The dashboard's lead filter panel (web refine.ts): dismissed businesses are hidden until asked for.
struct LeadRefine: Equatable {
    enum Reach: String, CaseIterable, Identifiable {
        case email, people, website, phone, socials, noWebsite = "no_website"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .email: "Has email"
            case .people: "Has people"
            case .website: "Has website"
            case .phone: "Has phone"
            case .socials: "Has socials"
            case .noWebsite: "No website"
            }
        }
    }

    var q = ""
    var reach: Set<Reach> = []
    var statuses: Set<LeadStatus> = []
    var providers: Set<String> = []
    var enrichment: Set<LeadEnrichment> = []
    var hideContacts = false
    var hideDismissed = true
    var excludeChains = false
    var minRating: Double?
    var minReviews = 0
    var maxReviews = 0
    var minScore = 0
    var category = ""
    var tag = ""
    /// Limit the list to what the map last showed (filter.bounds).
    var inView = false

    /// The API filter. `bounds` applies only while `inView` is on.
    func filter(searchID: String?, bounds: WorkspaceDocument?) -> WorkspaceDocument {
        var f: WorkspaceDocument = [:]
        if let searchID, !searchID.isEmpty { f["search_id"] = .string(searchID) }
        let text = q.trimmedField
        if !text.isEmpty { f["q"] = .string(text) }
        if reach.contains(.email) { f["has_email"] = .bool(true) }
        if reach.contains(.people) { f["has_people"] = .bool(true) }
        if reach.contains(.website) { f["has_website"] = .bool(true) }
        if reach.contains(.noWebsite) { f["has_website"] = .bool(false) }
        if reach.contains(.phone) { f["has_phone"] = .bool(true) }
        if reach.contains(.socials) { f["has_socials"] = .bool(true) }
        if hideContacts { f["in_contacts"] = .bool(false) }
        if !statuses.isEmpty {
            f["statuses"] = .strings(LeadStatus.allCases.filter(statuses.contains).map(\.rawValue))
        } else if hideDismissed {
            f["statuses"] = .strings([LeadStatus.new, .saved, .contacted].map(\.rawValue))
        }
        if !providers.isEmpty { f["providers"] = .strings(providers.sorted()) }
        if !enrichment.isEmpty { f["enrichment"] = .strings(LeadEnrichment.allCases.filter(enrichment.contains).map(\.rawValue)) }
        if excludeChains { f["exclude_chains"] = .bool(true) }
        if let minRating { f["min_rating"] = .number(Decimal(minRating)) }
        if minReviews > 0 { f["min_reviews"] = .integer(minReviews) }
        if maxReviews > 0 { f["max_reviews"] = .integer(maxReviews) }
        if minScore > 0 { f["min_score"] = .integer(minScore) }
        if !category.isEmpty { f["category"] = .string(category) }
        if !tag.isEmpty { f["tag"] = .string(tag) }
        if inView, let bounds { f["bounds"] = .object(bounds) }
        return f
    }

    struct Chip: Identifiable {
        let id: String
        let label: String
        let clear: (inout LeadRefine) -> Void
    }

    /// Each active filter as something the bar can show and clear, as refineChips does.
    var chips: [Chip] {
        var out = Reach.allCases.filter(reach.contains).map { r in
            Chip(id: "reach:\(r.rawValue)", label: r.label) { _ = $0.reach.remove(r) }
        }
        if let minRating { out.append(Chip(id: "rating", label: "\(minRating.formatted())+ stars") { $0.minRating = nil }) }
        if minReviews > 0 { out.append(Chip(id: "minReviews", label: "\(minReviews)+ reviews") { $0.minReviews = 0 }) }
        if maxReviews > 0 { out.append(Chip(id: "maxReviews", label: "Up to \(maxReviews) reviews") { $0.maxReviews = 0 }) }
        if minScore > 0 { out.append(Chip(id: "minScore", label: "Score \(minScore)+") { $0.minScore = 0 }) }
        for s in LeadStatus.allCases where statuses.contains(s) {
            out.append(Chip(id: "status:\(s.rawValue)", label: s.label) { _ = $0.statuses.remove(s) })
        }
        for e in LeadEnrichment.allCases where enrichment.contains(e) {
            out.append(Chip(id: "enrich:\(e.rawValue)", label: e.label) { _ = $0.enrichment.remove(e) })
        }
        for p in providers.sorted() {
            out.append(Chip(id: "provider:\(p)", label: p.workspaceLabel) { _ = $0.providers.remove(p) })
        }
        if !category.isEmpty { out.append(Chip(id: "category", label: category) { $0.category = "" }) }
        if !tag.isEmpty { out.append(Chip(id: "tag", label: "#\(tag)") { $0.tag = "" }) }
        if inView { out.append(Chip(id: "inView", label: "In map view") { $0.inView = false }) }
        if hideContacts { out.append(Chip(id: "hideContacts", label: "Not in contacts") { $0.hideContacts = false }) }
        if excludeChains { out.append(Chip(id: "excludeChains", label: "No chains") { $0.excludeChains = false }) }
        if !hideDismissed && statuses.isEmpty {
            out.append(Chip(id: "dismissed", label: "Dismissed shown") { $0.hideDismissed = true })
        }
        if !q.trimmedField.isEmpty { out.append(Chip(id: "q", label: "“\(q.trimmedField)”") { $0.q = "" }) }
        return out
    }
}

// MARK: - Config and money

/// The finder's configuration (GET /leads/config) read in its own terms.
struct LeadConfig {
    let raw: WorkspaceDocument
    init(_ raw: WorkspaceDocument) { self.raw = raw }

    var providers: [WorkspaceDocument] { raw.rows("providers") }
    var available: [WorkspaceDocument] { providers.filter { $0.flag("available") } }
    func provider(_ id: String) -> WorkspaceDocument? { providers.first { $0.recordID == id } }

    var webSearch: WorkspaceDocument { raw.object("web_search") }
    var webSearchAvailable: Bool { webSearch.flag("available") }

    /// The provider's name from the config, else its id in words.
    func providerName(_ id: String) -> String {
        guard let p = provider(id), !p.displayTitle.isEmpty else { return id.workspaceLabel }
        return p.displayTitle
    }

    /// What an enrichment run with these options can charge, and whether every needed price could be read.
    struct EnrichPlan {
        let lines: [String]
        let blocked: String?
        let paid: Bool
        let signature: String
        var text: String { lines.joined(separator: " ") }
    }

    func enrichPlan(count: Int, people: Bool, webSearch: Bool) -> EnrichPlan {
        let site = enrichPrice, person = personEmailPrice, search = webSearchPrice
        var lines: [String] = []
        var missing: [String] = []
        switch site {
        case .each(let cost):
            lines.append("Up to \(LeadMoney.text(cost * Decimal(count))) to read \(count.formatted()) website\(count == 1 ? "" : "s") (\(LeadMoney.text(cost)) each). A business with no website isn't charged and a site that can't be read is refunded.")
        case .free, .ownKey: lines.append("Reading websites has no Warmbly charge on this workspace.")
        case .unknown, .unavailable: missing.append("reading a website")
        }
        if people {
            switch person {
            case .each(let cost): lines.append("Working out a person's address costs \(LeadMoney.text(cost)) each, refunded when none is confirmed. The number of people isn't known until the sites are read.")
            case .free, .ownKey: lines.append("Working out people's addresses has no Warmbly charge.")
            case .unknown, .unavailable: missing.append("working out a person's address")
            }
        }
        if webSearch, webSearchAvailable {
            switch search {
            case .each(let cost): lines.append("Each web search for a missing or blocked site costs \(LeadMoney.text(cost)).")
            case .free, .ownKey: lines.append("Web searches have no Warmbly charge.")
            case .unknown, .unavailable: missing.append("a web search")
            }
        }
        let blocked = missing.isEmpty ? nil
            : "The price for \(missing.joined(separator: " and ")) couldn't be read, so this can't start. Pull to refresh the lead finder, or turn that option off."
        let paid = site.charge != nil || (people && person.charge != nil) || (webSearch && webSearchAvailable && search.charge != nil)
        let signature = [site.token, people ? person.token : "-", webSearch && webSearchAvailable ? search.token : "-"].joined(separator: "|")
        return EnrichPlan(lines: lines, blocked: blocked, paid: paid, signature: signature)
    }
}

enum LeadMoney {
    static func text(_ value: Decimal) -> String { WFormat.usd(NSDecimalNumber(decimal: value).doubleValue, precise: true) }
}

/// The workspace balance where the member may read it (GET /subscription/balance needs Manage billing).
struct LeadBalanceRow: View {
    @Environment(AppEnvironment.self) private var env
    @State private var text: String?

    var body: some View {
        Group {
            if env.session.can(.manageBilling) {
                LabeledContent("Workspace balance", value: text ?? "Loading…")
            } else {
                Text("Charges come out of the workspace balance, which billing members can see.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .task(id: env.session.currentOrgID) {
            text = nil
            guard env.session.can(.manageBilling) else { return }
            guard let value: WorkspaceDocument = try? await env.api.get("subscription/balance") else {
                text = "Unavailable"
                return
            }
            if value.flag("unlimited") { text = "Not metered" }
            else { text = LeadMoney.amount(value, "balance_usd").map(LeadMoney.text) ?? "Unavailable" }
        }
    }
}

// MARK: - Errors

enum LeadFinderError {
    /// Runs `operation`, rewording finder refusals for mobile; sign-in and scope refusals pass through untouched.
    @MainActor
    static func translate<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let api as APIError {
            guard let message = message(api) else { throw api }
            throw WorkspaceIssue(message)
        }
    }

    static func message(_ api: APIError) -> String? {
        switch api.code {
        case "insufficient_credits":
            return "The workspace balance is too low for this, so it didn't run. Anything already charged is shown with the run or search. Billing is read-only in this app."
        case "usage_cap_exceeded":
            return "This would go past the workspace's spend limit, so it didn't run. Anything already charged is shown with the run or search. Billing is read-only in this app."
        case "lead_search_exhausted": return "This search has no more results."
        case "lead_selection_too_large": return "Select at most 5,000 businesses at a time."
        case "lead_provider_key", "lead_provider_quota": return api.localizedDescription
        case "idempotency_outcome_unknown":
            return "The earlier attempt ended without a clear answer, so it was not sent again. Check the results before trying once more."
        default:
            if case .server(409, _) = api,
               api.localizedDescription.contains("Idempotency-Key") || api.localizedDescription.contains("identical request") {
                return "The earlier attempt is still finishing or already went through, so it was not sent again. Check the results before trying once more."
            }
            return nil
        }
    }
}

// MARK: - Evidence

/// What checking an address said, in the dashboard's words (verdict.tsx).
struct LeadVerdict {
    let label: String
    let symbol: String
    let color: Color
    var hint = ""

    static func email(_ status: String) -> LeadVerdict {
        switch status {
        case "valid": LeadVerdict(label: "Valid", symbol: "checkmark.circle.fill", color: WTheme.positive)
        case "risky": LeadVerdict(label: "Risky", symbol: "exclamationmark.triangle.fill", color: WTheme.warning)
        case "invalid": LeadVerdict(label: "Invalid", symbol: "xmark.circle.fill", color: WTheme.negative)
        case "suppressed": LeadVerdict(label: "Suppressed", symbol: "hand.raised.fill", color: WTheme.inkSecondary)
        default: LeadVerdict(label: "Unchecked", symbol: "questionmark.circle", color: WTheme.inkSecondary)
        }
    }

    static func person(_ p: WorkspaceDocument) -> LeadVerdict {
        let pattern = p.text("email_source") == "pattern"
        switch p.text("email_status") {
        case "valid":
            return LeadVerdict(label: "Confirmed", symbol: "checkmark.circle.fill", color: WTheme.positive,
                               hint: pattern ? "Worked out from the name and confirmed by their mail server" : "Their mail server confirmed this address")
        case "risky":
            return LeadVerdict(label: "Risky", symbol: "exclamationmark.triangle.fill", color: WTheme.warning, hint: "The server accepts it but may not deliver")
        case "invalid":
            return LeadVerdict(label: "Not deliverable", symbol: "xmark.circle.fill", color: WTheme.negative, hint: "Their mail server refused this address")
        case "suppressed":
            return LeadVerdict(label: "Suppressed", symbol: "hand.raised.fill", color: WTheme.inkSecondary, hint: "On your suppression list, so it is never mailed")
        case "guessed":
            let likely = p.int("email_confidence") >= 50
            return LeadVerdict(label: likely ? "Likely" : "Best guess", symbol: "sparkles", color: likely ? WTheme.accentDeep : WTheme.warning,
                               hint: likely ? "Follows the address shape this business uses; their server could not confirm it"
                                   : "The most common address shape; nothing could confirm it")
        case "unknown":
            return LeadVerdict(label: "Unconfirmed", symbol: "questionmark.circle", color: WTheme.inkSecondary, hint: "Their mail server would not say")
        default:
            return LeadVerdict(label: p.text("email_source") == "manual" ? "Typed in" : "Unchecked", symbol: "questionmark.circle",
                               color: WTheme.inkSecondary, hint: "Not checked yet")
        }
    }
}

extension Dictionary where Key == String, Value == WorkspaceValue {
    /// The best verdict among a lead's addresses, for the row.
    var leadEmailVerdict: LeadVerdict? {
        let statuses = rows("emails").map { $0.text("status") }
        guard !statuses.isEmpty || !text("email").isEmpty else { return nil }
        for s in ["valid", "risky", "unknown", "", "invalid", "suppressed"] where statuses.contains(s) { return .email(s) }
        return .email("")
    }

    /// Why a site could not be read, as a fact about the site (unread.ts).
    var leadUnreadDetail: String {
        let site = self
        var reason = site.text("unread")
        let error = site.text("error")
        if reason.isEmpty {
            if error.range(of: #"answered (401|403|406|429|503)\b"#, options: .regularExpression) != nil { reason = "blocked" }
            else if error.contains("robots.txt") { reason = "robots" }
        }
        switch reason {
        case "blocked": return "This website doesn't let automated visitors read it."
        case "robots": return "This website asks crawlers not to read it, so it was left alone."
        default:
            let why = error.trimmedField.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return why.isEmpty ? "The website didn't respond when it was read." : why.prefix(1).uppercased() + why.dropFirst() + "."
        }
    }
}

// MARK: - Geography

extension Dictionary where Key == String, Value == WorkspaceValue {
    func coordinate(_ latitude: String = "latitude", _ longitude: String = "longitude") -> CLLocationCoordinate2D? {
        guard let lat = Double(text(latitude)), let lng = Double(text(longitude)) else { return nil }
        // A lead the provider placed nowhere sits at 0,0; it is not on the map.
        guard lat != 0 || lng != 0 else { return nil }
        let point = CLLocationCoordinate2D(latitude: lat, longitude: lng)
        return CLLocationCoordinate2DIsValid(point) ? point : nil
    }
}

extension CLLocationCoordinate2D {
    var leadPoint: WorkspaceDocument { ["lat": .number(Decimal(latitude)), "lng": .number(Decimal(longitude))] }
}

extension MKCoordinateRegion {
    /// The region as a LeadBounds, clamped to the map.
    var searchBounds: WorkspaceDocument {
        func longitude(_ value: Double) -> Double {
            if value > 180 { return value - 360 }
            if value < -180 { return value + 360 }
            return value
        }
        let lat = span.latitudeDelta / 2
        let lng = min(180, span.longitudeDelta / 2)
        return [
            "north": .number(Decimal(min(90, center.latitude + lat))), "south": .number(Decimal(max(-90, center.latitude - lat))),
            "west": .number(Decimal(longitude(center.longitude - lng))), "east": .number(Decimal(longitude(center.longitude + lng)))
        ]
    }

    /// The same bounds rounded to about 100 m, so small pans don't refetch the list (as the dashboard rounds).
    var roundedBounds: WorkspaceDocument {
        searchBounds.mapValues { value in
            guard let raw = Double(value.text) else { return value }
            return .number(Decimal((raw * 1000).rounded() / 1000))
        }
    }

    init?(leadBounds b: WorkspaceDocument) {
        guard let ne = b.coordinate("north", "east"), let sw = b.coordinate("south", "west") else { return nil }
        let center = CLLocationCoordinate2D(latitude: (ne.latitude + sw.latitude) / 2, longitude: (ne.longitude + sw.longitude) / 2)
        self.init(center: center, span: .init(latitudeDelta: max(0.004, ne.latitude - sw.latitude) * 1.15,
                                              longitudeDelta: max(0.004, abs(ne.longitude - sw.longitude)) * 1.15))
    }

    /// The smallest region holding every point, padded a little.
    init?(fitting points: [CLLocationCoordinate2D]) {
        guard let first = points.first else { return nil }
        var south = first.latitude, north = first.latitude, west = first.longitude, east = first.longitude
        for p in points.dropFirst() {
            south = Swift.min(south, p.latitude); north = Swift.max(north, p.latitude)
            west = Swift.min(west, p.longitude); east = Swift.max(east, p.longitude)
        }
        self.init(center: .init(latitude: (south + north) / 2, longitude: (west + east) / 2),
                  span: .init(latitudeDelta: Swift.max(0.01, (north - south) * 1.3), longitudeDelta: Swift.max(0.01, (east - west) * 1.3)))
    }
}

enum LeadGeo {
    static let earthRadiusM = 6_371_000.0
    /// OpenStreetMap searches up to this many km² at once (osmMaxAreaKM2).
    static let osmMaxKm2 = 2500.0

    static func areaKm2(_ b: WorkspaceDocument) -> Double {
        guard let n = Double(b.text("north")), let s = Double(b.text("south")),
              let e = Double(b.text("east")), let w = Double(b.text("west")) else { return 0 }
        let mid = (s + n) / 2 * .pi / 180
        let h = (n - s) * .pi / 180 * earthRadiusM
        let width = (e - w) * .pi / 180 * earthRadiusM * cos(mid)
        return abs(h * width) / 1e6
    }

    static func describe(_ area: WorkspaceDocument) -> String {
        if area.text("kind") == "circle", let r = Double(area.text("radius_m")) {
            let size = r >= 1000 ? "\((r / 1000).formatted(.number.precision(.fractionLength(r >= 10_000 ? 0 : 1)))) km" : "\(Int(r)) m"
            return "Circle, \(size) radius"
        }
        let km = areaKm2(area.object("bounds"))
        let size = km >= 10 ? "\(Int(km.rounded())) km²" : "\(km.formatted(.number.precision(.fractionLength(1)))) km²"
        return (area.text("kind") == "polygon" ? "Drawn area, " : "Rectangle, ") + size
    }
}

/// The finder refuses restricted members on every route; say so instead of loading.
struct LeadRestrictedNotice: View {
    var body: some View {
        ContentUnavailableView("Not available with your access",
                               systemImage: "lock",
                               description: Text("Your roles cover the campaigns and mailboxes shared with you. The lead finder is a workspace-wide tool."))
    }
}

/// Any, yes or no over an optional boolean filter field; shared with the contact filters.
struct WorkspaceBooleanFilter: View {
    let title: String
    @Binding var value: WorkspaceValue?

    var body: some View {
        Picker(title, selection: Binding<Bool?>(
            get: { if case .bool(let selected) = value { return selected }; return nil },
            set: { value = $0.map(WorkspaceValue.bool) }
        )) {
            Text("Any").tag(Bool?.none)
            Text("Yes").tag(Optional(true))
            Text("No").tag(Optional(false))
        }
    }
}

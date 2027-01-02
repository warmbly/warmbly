import SwiftUI

// MARK: - Prices

/// What one metered unit costs, as the config reported it. Unknown never reads as free.
enum LeadPrice: Equatable {
    /// A known zero: an unmetered instance or a unit priced at nothing.
    case free
    /// No Warmbly charge; the workspace's own key is billed by that provider.
    case ownKey(String)
    /// This much Warmbly charge per unit.
    case each(Decimal)
    /// The config sent no readable price, so nothing metered may run on it.
    case unknown
    /// The source or service is not set up.
    case unavailable

    init(_ amount: Decimal?) {
        guard let amount else { self = .unknown; return }
        self = amount == 0 ? .free : .each(amount)
    }

    /// A price a member can review before it runs.
    var reviewable: Bool {
        switch self {
        case .free, .ownKey, .each: true
        case .unknown, .unavailable: false
        }
    }

    var charge: Decimal? { if case .each(let value) = self { return value }; return nil }

    /// Compared before a write, so a changed price never carries an earlier confirmation.
    var token: String {
        switch self {
        case .free: "free"
        case .ownKey(let name): "own:\(name)"
        case .each(let value): "each:\(value)"
        case .unknown: "unknown"
        case .unavailable: "unavailable"
        }
    }

    /// A short value for a price row, `unit` naming what one charge buys.
    func label(_ unit: String = "each") -> String {
        switch self {
        case .free: "No Warmbly charge"
        case .ownKey(let name): "No Warmbly charge, billed by your own \(name) key"
        case .each(let value): "\(LeadMoney.text(value)) \(unit)"
        case .unknown: "Price not available"
        case .unavailable: "Not set up"
        }
    }
}

extension LeadMoney {
    /// A non-negative amount the server sent as a number; nil when it is missing or malformed.
    static func amount(_ record: WorkspaceDocument, _ key: String) -> Decimal? {
        guard case .number(let value) = record[key], !value.isNaN, value >= 0 else { return nil }
        return value
    }

    /// What was charged, worded so a missing figure is never shown as nothing.
    static func charged(_ record: WorkspaceDocument, _ key: String = "charged_usd") -> String {
        guard let value = amount(record, key) else { return "Not reported" }
        return value > 0 ? text(value) : "No Warmbly charge"
    }
}

extension LeadConfig {
    var enrichPrice: LeadPrice { LeadPrice(LeadMoney.amount(raw, "enrich_cost_usd")) }
    var personEmailPrice: LeadPrice { LeadPrice(LeadMoney.amount(raw, "person_email_cost_usd")) }
    var webSearchPrice: LeadPrice { webSearchAvailable ? LeadPrice(LeadMoney.amount(webSearch, "cost_usd")) : .unavailable }

    /// What one page from `provider` costs (OpenStreetMap is never metered; an instance key is).
    func searchPrice(_ provider: WorkspaceDocument) -> LeadPrice {
        guard !provider.isEmpty, provider.flag("available") else { return .unavailable }
        if provider.recordID == "osm" { return .free }
        switch provider.text("key_source") {
        case "workspace": return .ownKey(provider.displayTitle)
        case "instance": return LeadPrice(LeadMoney.amount(provider, "cost_usd"))
        default: return .unknown
        }
    }

    /// The provider a new search starts on: the server's default only when it is free or the workspace's own key.
    var safeDefaultProvider: String {
        let preferred = available.first { $0.recordID == raw.text("default_provider") }
        if let preferred {
            switch searchPrice(preferred) {
            case .free, .ownKey: return preferred.recordID
            default: break
            }
        }
        return available.first { searchPrice($0) == .free }?.recordID ?? "osm"
    }

    /// The price words for a page from `provider`.
    func pagePriceText(_ provider: WorkspaceDocument) -> String {
        let price = searchPrice(provider)
        switch price {
        case .each: return price.label("per page of up to \(provider.int("page_size")) results")
        case .unavailable: return "Needs a key under Integrations"
        default: return price.label()
        }
    }
}

// MARK: - Retry identity

/// One metered request under one Idempotency-Key, trusted for 20 of the server's 24 hours.
struct LeadAttempt {
    struct Prepared: Equatable, Sendable {
        let path: String
        let body: Data
        let key: String
        let owner: WorkspaceOwner
    }

    private(set) var prepared: Prepared?
    private var issuedAt: Date?
    private(set) var outcome: SendAttempt.Outcome?

    /// Sorted keys, so the same request always encodes to the same bytes the server hashes with the key.
    static func encode(_ body: WorkspaceDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(body)
    }

    private var expired: Bool {
        guard let issuedAt else { return false }
        return !SendAttempt.keyIsLive(since: issuedAt)
    }

    /// The last attempt may have run on the server.
    var mayHaveRun: Bool {
        switch outcome {
        case .retrySafe, .processing, .unknown: true
        case .notSent, nil: false
        }
    }

    /// Retrying can no longer prove anything: the server could not say, or the key has lapsed.
    var unknown: Bool { outcome == .unknown || (mayHaveRun && expired) }

    /// Sending this now would be a new operation while an earlier one may have run.
    func needsConsent(_ path: String, _ body: Data, owner: WorkspaceOwner?) -> Bool {
        guard mayHaveRun else { return false }
        if unknown { return true }
        return prepared?.path != path || prepared?.body != body || prepared?.owner != owner
    }

    func needsConsent(_ path: String, _ document: WorkspaceDocument, owner: WorkspaceOwner?) -> Bool {
        guard let body = try? Self.encode(document) else { return mayHaveRun }
        return needsConsent(path, body, owner: owner)
    }

    /// The request to send: the earlier bytes and key while nothing changed, a fresh key otherwise.
    mutating func prepare(_ path: String, _ document: WorkspaceDocument, owner: WorkspaceOwner?) throws -> Prepared {
        guard let owner else { throw RequestScopeError.workspaceUnconfirmed }
        let body = try Self.encode(document)
        if needsConsent(path, body, owner: owner) { throw WorkspaceIssue(Self.consentMessage) }
        if let prepared, prepared.path == path, prepared.body == body, prepared.owner == owner, !expired { return prepared }
        let next = Prepared(path: path, body: body, key: UUID().uuidString, owner: owner)
        prepared = next
        issuedAt = Date()
        outcome = nil
        return next
    }

    /// The member chose a new attempt although the earlier one may have run.
    mutating func startOver() {
        prepared = nil
        issuedAt = nil
        outcome = nil
    }

    mutating func succeeded() { startOver() }

    /// Records how an attempt failed and returns the error to show; sign-in and cancellation pass through.
    mutating func failed(_ error: Error, charged: Bool) -> Error {
        let classified = SendAttempt.classify(error)
        switch classified {
        case .notSent:
            // A refusal before the key was read (sign-in, role, rate) keeps an earlier uncertainty.
            if !mayHaveRun || Self.answersForKey(error) {
                prepared = nil
                issuedAt = nil
                outcome = .notSent
            }
        case .unknown:
            outcome = .unknown
        case .retrySafe, .processing:
            if outcome != .unknown { outcome = classified }
        }
        if let api = error as? APIError, api.code == "reauth_required" { return error }
        if error is CancellationError || (error as? RequestScopeError) == .signedOut { return error }
        if classified == .notSent && !mayHaveRun {
            if let api = error as? APIError, let message = LeadFinderError.message(api) { return WorkspaceIssue(message) }
            return error
        }
        return WorkspaceIssue(status(charged: charged) ?? error.localizedDescription)
    }

    private static func answersForKey(_ error: Error) -> Bool {
        guard case let APIError.server(status, _) = error else { return false }
        return status != 401 && status != 403 && status != 428 && status != 429
    }

    /// What to say while the last attempt may have run; nil when it can't have.
    func status(charged: Bool) -> String? {
        guard mayHaveRun else { return nil }
        let what = charged ? "may already have run and been charged" : "may already have run"
        if unknown {
            return "Warmbly can't tell whether this ran, so nothing more was sent. Check the results first; start a new attempt only once you know it didn't run\(charged ? ", because a new attempt is charged again" : "")."
        }
        if outcome == .processing {
            return "This is still finishing on the server. Wait a moment, then try again without changes to see how it ended."
        }
        return "Warmbly didn't hear back, so this \(what). Try again without changes to get its answer; it won't run twice. Changing anything first starts a new attempt, and Warmbly asks before that."
    }

    static let consentMessage = "An earlier attempt may already have run, so nothing was sent. Check the results, or choose Start a new attempt."
}

extension APIClient {
    /// Sends exactly the prepared bytes under the prepared key.
    func leadSend(_ prepared: LeadAttempt.Prepared) async throws -> WorkspaceValue {
        try await request(.post, prepared.path, bodyData: prepared.body, idempotencyKey: prepared.key)
    }
}

/// Shown while an earlier metered attempt may have run: inspect first, or explicitly start again.
struct LeadAttemptNotice: View {
    @Binding var attempt: LeadAttempt
    let charged: Bool
    var inspectTitle = "Check the results"
    var inspect: (() -> Void)?
    @State private var confirming = false

    var body: some View {
        if let status = attempt.status(charged: charged) {
            Section {
                Label(status, systemImage: attempt.unknown ? "questionmark.circle" : "clock.arrow.circlepath")
                    .font(.footnote)
                    .foregroundStyle(WTheme.warning)
                if let inspect { Button(inspectTitle, systemImage: "magnifyingglass", action: inspect) }
                Button("Start a new attempt", systemImage: "arrow.counterclockwise") { confirming = true }
            }
            .confirmationDialog("Start a new attempt?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Start a new attempt") { attempt.startOver() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(charged ? "If the earlier attempt ran, the next one runs again and is charged again. Check the results first if you aren't sure."
                     : "If the earlier attempt ran, the next one runs again. Check the results first if you aren't sure.")
            }
        }
    }
}

// MARK: - Confirmation

/// The exact thing a confirmation showed, so a changed filter, count, price, provider or member never inherits it.
struct LeadAsk: Equatable {
    let owner: WorkspaceOwner?
    let signature: String
    let message: String

    static let changed = "What you reviewed changed (the selection, price, source or workspace), so nothing ran. Review it again."
}

// MARK: - Rechecks before a metered write

enum LeadRecheck {
    /// The finder config as the server reports it now.
    @MainActor
    static func config(_ api: APIClient) async throws -> LeadConfig {
        let raw: WorkspaceDocument = try await api.get("leads/config")
        return LeadConfig(raw)
    }

    /// Refuses when a price changed since it was reviewed.
    static func same(_ reviewed: LeadPrice, _ now: LeadPrice, what: String) throws {
        guard reviewed == now else {
            throw WorkspaceIssue(now.reviewable
                ? "The price for \(what) changed to \(now.label()) since you reviewed it, so nothing ran. Review it again."
                : "The price for \(what) can't be read right now, so nothing ran. Try again later.")
        }
    }

    /// How many businesses an all-matching selection covers now, capped as the server caps it.
    @MainActor
    static func liveCount(_ api: APIClient, _ selection: WorkspaceDocument) async throws -> Int? {
        guard selection.flag("all") else { return nil }
        let body: WorkspaceDocument = ["filter": .object(selection.object("filter")), "limit": .integer(1)]
        let page: WorkspaceDocument = try await api.post("leads/query", body: body)
        guard case .number = page.object("pagination")["total"] else {
            throw WorkspaceIssue("Warmbly couldn't count the matching businesses, so nothing ran. Try again.")
        }
        return min(page.object("pagination").int("total"), LeadPick.cap)
    }

    /// Refuses when an all-matching selection now covers a different number than was reviewed.
    @MainActor
    static func sameCount(_ api: APIClient, _ selection: WorkspaceDocument, reviewed: Int) async throws {
        guard let now = try await liveCount(api, selection) else { return }
        guard now == reviewed else {
            throw WorkspaceIssue("These filters now match \(now.formatted()) businesses instead of the \(reviewed.formatted()) you reviewed, so nothing ran. Review it again.")
        }
    }
}

// MARK: - Links

enum LeadLink {
    /// An http(s) address with a host and no embedded sign-in; anything else is shown as text only.
    static func web(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }

    /// A tel: link from digits and a leading plus only.
    static func phone(_ raw: String) -> URL? {
        var digits = ""
        for c in raw where c.isASCII && (c.isNumber || (c == "+" && digits.isEmpty)) { digits.append(c) }
        guard digits.filter(\.isNumber).count >= 3 else { return nil }
        return URL(string: "tel:" + digits)
    }

    /// A mailto: link for one plain address.
    static func mail(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.range(of: #"^[^\s@:/?#]+@[^\s@:/?#]+\.[^\s@:/?#]+$"#, options: .regularExpression) != nil else { return nil }
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = text
        return parts.url
    }
}

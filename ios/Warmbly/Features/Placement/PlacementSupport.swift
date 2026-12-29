import Foundation
import SwiftUI

/// Placement labels and arithmetic, mirroring `web/src/components/app/placement/tests/placementTests.ts`.
enum Placement {
    static let panelLabel = ["instance": "Shared panel", "workspace": "Your seed inboxes", "cloud": "Warmbly Cloud panel"]
    static let panelHint = [
        "instance": "Seed inboxes run for every workspace on this instance.",
        "workspace": "Test mailboxes your workspace marked as seeds.",
        "cloud": "Warmbly Cloud's seed inboxes, reached through your linked account."
    ]
    static let folderLabel = [
        "inbox": "Inbox", "promotions": "Promotions", "other": "Other tab", "spam": "Spam",
        "missing": "Not observed by timeout", "unknown": "Folder unknown", "archive": "Archive", "custom": "Custom folder",
        "pending": "Waiting", "failed": "Not sent", "cancelled": "Cancelled"
    ]
    static let originLabel = ["manual": "Manual", "monitor": "Monitor", "admin": "Operator", "remote": "Linked instance", "batch": "Batch"]
    static let trackingLabel = ["campaign": "As the campaign", "on": "On", "off": "Off", "compare": "Compare with and without"]
    static let paceLabel = ["spaced": "Spaced", "quick": "Quick"]
    static let statusLabel = ["completed_with_warnings": "Completed with warnings", "deferred": "Waiting to retry"]
    static let senderStatuses = ["queued", "deferred", "running", "completed", "skipped", "failed", "cancelled"]
    static let senderSorts = [("worst", "Worst inbox rate"), ("best", "Best inbox rate"), ("email", "Address"), ("status", "Status")]
    /// Mirrors config.PlacementQuickSpacingSeconds.
    static let quickSpacingSeconds = 8

    /// A whole count the server sent, or a dash when the key is missing, so an absent value never reads as zero.
    static func count(_ record: WorkspaceDocument, _ key: String) -> String {
        guard let value = Int(record.text(key)) else { return "–" }
        return value.formatted()
    }

    static func panel(_ key: String) -> String { panelLabel[key] ?? key.workspaceLabel }
    static func folder(_ key: String) -> String { folderLabel[key] ?? key.workspaceLabel }
    static func status(_ key: String) -> String { statusLabel[key] ?? key.workspaceLabel }

    static func statusColor(_ key: String) -> Color {
        switch key {
        case "completed": WTheme.positive
        case "failed": WTheme.negative
        case "completed_with_warnings", "deferred", "skipped": WTheme.warning
        case "running", "queued": WTheme.accentDeep
        default: WTheme.inkSecondary
        }
    }

    static func folderColor(_ key: String) -> Color {
        switch key {
        case "inbox": WTheme.positive
        case "spam": WTheme.negative
        case "failed": WTheme.warning
        case "promotions", "other": WTheme.accentDeep
        default: WTheme.inkSecondary
        }
    }

    /// A 0..1 fraction as a whole percentage, or a dash while nothing has a verdict.
    static func rate(_ record: WorkspaceDocument, _ key: String) -> String {
        guard let value = Double(record.text(key)) else { return "–" }
        return "\(Int((value * 100).rounded()))%"
    }

    static func rateColor(_ record: WorkspaceDocument, _ key: String) -> Color {
        guard let value = Double(record.text(key)) else { return WTheme.inkSecondary }
        return value >= 0.8 ? WTheme.positive : value >= 0.6 ? WTheme.warning : WTheme.negative
    }

    static func usd(_ record: WorkspaceDocument, _ key: String) -> String {
        WFormat.usd(Double(record.text(key)) ?? 0, precise: true)
    }

    static func date(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let parsed = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
        guard let parsed else { return raw }
        return parsed.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    /// What one paid test costs, as the server reported it.
    enum Price: Equatable {
        /// Dollars per paid test; zero means this server sells no tests past the free ones.
        case usd(Decimal)
        /// A previous release that prices only in credits, so no dollar amount can be shown or agreed.
        case creditsOnly
    }

    /// A monthly allowance read from a `usage` object; `allowance(_:)` is nil when any part is unreadable.
    struct Allowance: Equatable {
        let used: Int
        /// nil when the instance doesn't meter tests.
        let limit: Int?
        let price: Price
        /// nil when the balance is off or unread; the server still refuses what the workspace can't pay.
        let balance: Decimal?

        var free: Int? { limit.map { max(0, $0 - used) } }
    }

    /// A JSON number, never a string or null.
    static func number(_ value: WorkspaceValue?) -> Decimal? {
        if case .number(let decimal)? = value { return decimal }
        return nil
    }

    /// A whole non-negative JSON number.
    static func whole(_ value: WorkspaceValue?) -> Int? {
        guard let decimal = number(value), decimal >= 0, decimal <= Decimal(Int(Int32.max)) else { return nil }
        let int = NSDecimalNumber(decimal: decimal).intValue
        return Decimal(int) == decimal ? int : nil
    }

    /// A key that is missing or null, or holds a number.
    private static func optionalNumber(_ value: WorkspaceValue?) -> Bool {
        value == nil || value == .null || number(value) != nil
    }

    static func allowance(_ usage: WorkspaceDocument) -> Allowance? {
        guard let used = whole(usage["used"]), let rawLimit = usage["limit"] else { return nil }
        let limit: Int?
        if rawLimit == .null { limit = nil } else if let value = whole(rawLimit) { limit = value } else { return nil }
        let price: Price
        switch usage["price_per_test_usd"] {
        case .number(let value)? where value >= 0: price = .usd(value)
        case nil:
            // A previous release sends only credits_per_test.
            guard usage["credits_per_test"] == nil || whole(usage["credits_per_test"]) != nil else { return nil }
            price = (whole(usage["credits_per_test"]) ?? 0) > 0 ? .creditsOnly : .usd(0)
        default: return nil
        }
        guard optionalNumber(usage["balance_usd"]), optionalNumber(usage["credit_balance"]) else { return nil }
        let balance = number(usage["balance_usd"])
        if let balance, balance < 0 { return nil }
        return Allowance(used: used, limit: limit, price: price, balance: balance)
    }

    /// One validator for every placement overview: real usage, known flag types and whole counts.
    static func validOverview(_ data: WorkspaceDocument) -> Bool {
        guard case .object(let usage)? = data["usage"], allowance(usage) != nil,
              case .array(let items)? = data["panels"] else { return false }
        var seen = Set<String>()
        for item in items {
            guard case .object(let panel) = item, case .string(let key)? = panel["panel"], !key.isEmpty,
                  seen.insert(key).inserted, case .bool? = panel["available"], case .bool? = panel["metered"],
                  panel["seeds"] == nil || whole(panel["seeds"]) != nil else { return false }
            if let families = panel["families"], families != .null {
                guard case .array(let rows) = families else { return false }
                for row in rows {
                    guard case .object(let family) = row, case .string? = family["family"], whole(family["seeds"]) != nil else { return false }
                }
            }
        }
        return ["seeds_per_test", "spacing_seconds", "workspace_seeds"].allSatisfy { data[$0] == nil || whole(data[$0]) != nil }
    }

    /// What starting `tests` more costs against an allowance.
    struct Cost: Equatable {
        var paid = 0
        /// The paid tests' price in whole micro-dollars, the unit the server compares the agreed amount in.
        var usd: Decimal = 0
        /// Why the paid tests can't start; nil when nothing is paid or they can.
        var refusal: String?
    }

    static func cost(_ allowance: Allowance, tests: Int) -> Cost {
        guard let free = allowance.free else { return Cost() }
        let paid = max(0, tests - free)
        guard paid > 0 else { return Cost() }
        switch allowance.price {
        case .creditsOnly:
            return Cost(paid: paid, refusal: "This server prices tests past the free ones in credits, not US dollars, so the app can't show or agree to their cost. Tests on your own seed inboxes are never counted.")
        case .usd(let price):
            guard price > 0 else {
                return Cost(paid: paid, refusal: "This month's free tests are used up and this server sells no more. Tests on your own seed inboxes are never counted.")
            }
            // The server rounds the price to a micro-dollar before multiplying.
            var exact = price * 1_000_000
            var micro = Decimal()
            NSDecimalRound(&micro, &exact, 0, .plain)
            let usd = Decimal(paid) * micro / 1_000_000
            if let balance = allowance.balance, balance < usd {
                return Cost(paid: paid, usd: usd, refusal: "This costs \(money(usd)) and the workspace balance is \(money(balance)), so it can't start. Take a smaller test, or test on your own seed inboxes, which are never counted.")
            }
            return Cost(paid: paid, usd: usd)
        }
    }

    /// A batch preview the app can price; `init` fails on a missing, malformed or inconsistent answer.
    struct BatchQuote: Equatable {
        let matched: Int
        let selected: Int
        let inactive: Int
        let domains: Int
        let providers: [WorkspaceDocument]
        let tests: Int
        let maxSends: Int
        let sendersMax: Int
        let concurrency: Int
        /// False when the panel isn't counted against an allowance (`usage.limit` null).
        let metered: Bool
        let freeTests: Int
        let cost: Cost
        let balance: Decimal?

        init?(_ data: WorkspaceDocument) {
            guard let matched = Placement.whole(data["matched"]), let selected = Placement.whole(data["selected"]),
                  let tests = Placement.whole(data["tests"]), let maxSends = Placement.whole(data["max_sends"]),
                  let free = Placement.whole(data["free_tests"]), let paid = Placement.whole(data["paid_tests"]),
                  selected <= matched,
                  case .object(let usage)? = data["usage"], let allowance = Placement.allowance(usage) else { return nil }
            let optional = ["inactive", "domains", "senders_max", "concurrency", "variants", "seeds_per_test"]
            guard optional.allSatisfy({ data[$0] == nil || Placement.whole(data[$0]) != nil }) else { return nil }
            let inactive = Placement.whole(data["inactive"]) ?? 0
            guard inactive <= selected else { return nil }
            if let variants = Placement.whole(data["variants"]), variants > 0, tests != selected * variants { return nil }
            if let perTest = Placement.whole(data["seeds_per_test"]), maxSends != tests * perTest { return nil }
            let metered: Bool
            switch data["metered"] {
            case .bool(let value)?: metered = value
            case nil: metered = allowance.limit != nil
            default: return nil
            }
            guard metered == (allowance.limit != nil) else { return nil }
            var cost = Cost()
            if metered {
                guard let left = allowance.free, free == min(tests, left), free + paid == tests else { return nil }
                cost = Placement.cost(allowance, tests: tests)
                guard cost.paid == paid else { return nil }
                if paid > 0, case .usd(let price) = allowance.price, price > 0 {
                    // The server's figure has to be the same amount the app would agree to.
                    guard let sent = Placement.number(data["cost_usd"]), abs(sent - cost.usd) <= Decimal(string: "0.000001")! else { return nil }
                }
            } else {
                // An unmetered preview leaves both counts at zero.
                guard free == 0, paid == 0 else { return nil }
            }
            if let providers = data["providers"], providers != .null {
                guard case .array(let rows) = providers, rows.count == providers.records.count else { return nil }
            }
            self.matched = matched
            self.selected = selected
            self.inactive = inactive
            self.domains = Placement.whole(data["domains"]) ?? 0
            self.providers = data.rows("providers")
            self.tests = tests
            self.maxSends = maxSends
            self.sendersMax = Placement.whole(data["senders_max"]) ?? 0
            self.concurrency = Placement.whole(data["concurrency"]) ?? 0
            self.metered = metered
            self.freeTests = free
            self.cost = cost
            self.balance = allowance.balance
        }

        var overMax: Bool { sendersMax > 0 && selected > sendersMax }
    }

    static func money(_ value: Decimal) -> String {
        WFormat.usd(NSDecimalNumber(decimal: value).doubleValue, precise: true)
    }

    /// The sentence for a refusal from the start endpoints, as the web dialog words it.
    static func message(for error: Error, panel: String, chosenSeeds: Bool) -> String {
        guard let api = error as? APIError else { return error.localizedDescription }
        switch api.code {
        case "placement_not_entitled": return "Placement tests need an active trial or subscription."
        case "placement_quota_exceeded": return "This month's free placement tests are used up. Tests on your own seed inboxes are never counted."
        case "placement_too_many_running": return "Three tests are already running in this workspace. Wait for one to finish, or cancel one."
        case "placement_sender_busy": return "This mailbox is still sending another test. Pick another mailbox or wait until that one has sent every copy."
        case "placement_sender_unavailable": return "This mailbox cannot send a test: it is not connected, or it is a seed inbox itself."
        case "placement_daily_budget":
            return chosenSeeds ? "\(api.localizedDescription) Choose fewer seed inboxes, pick another mailbox, or try again tomorrow."
                : "This mailbox has too little of today's sending limit left for a useful test. Pick another mailbox or try again tomorrow."
        case "placement_no_seeds":
            if panel != "workspace" { return "This panel has no seed inbox this mailbox can reach. Seeds on the sender's own domain are always skipped." }
            return chosenSeeds ? "Every seed inbox you chose is on the sender's own domain. Choose others, or another sender."
                : "None of your seed inboxes can take this test. Add a seed inbox on a different domain than the sender."
        case "insufficient_credits": return "The workspace balance is too low for this test. Take a smaller test, or test on your own seed inboxes, which are never counted."
        case "usage_cap_exceeded": return "This test would go past the workspace's spend limit."
        case "placement_invalid_seeds": return "A seed inbox you chose is no longer a connected seed. Choose again."
        case "placement_panel_unavailable": return "The Warmbly Cloud panel needs this instance linked to Warmbly Cloud."
        case "placement_invalid_tracking": return "This campaign sends plain text, which carries no tracking. Pick Off or As the campaign."
        default: return api.localizedDescription
        }
    }
}

/// The folder counts of a test, batch or group: the headline rates and where each copy went.
struct PlacementCounts: View {
    let counts: WorkspaceDocument

    var body: some View {
        if counts.isEmpty {
            Text("No results yet.").foregroundStyle(.secondary)
        } else {
            HStack(spacing: 0) {
                stat("Inbox", "inbox_rate")
                stat("Tabs", "tabs_rate")
                stat("Spam", "spam_rate")
                stat("Missing", "missing_rate")
            }
            .padding(.vertical, 4)
            let landed = ["inbox", "promotions", "other", "spam", "missing", "unknown", "archive", "custom", "pending", "failed", "cancelled"]
            ForEach(landed.filter { counts.int($0) > 0 }, id: \.self) { key in
                LabeledContent(Placement.folder(key)) {
                    Text("\(counts.int(key))").monospacedDigit().foregroundStyle(Placement.folderColor(key))
                }
            }
            LabeledContent("Delivered", value: "\(counts.int("delivered")) of \(counts.int("total"))")
        }
    }

    private func stat(_ title: String, _ key: String) -> some View {
        VStack(spacing: 2) {
            Text(Placement.rate(counts, key)).font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(key == "inbox_rate" ? Placement.rateColor(counts, key) : WTheme.ink)
            Text(title).font(.caption).foregroundStyle(WTheme.inkSecondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// Polls a `WorkspaceScreen` while work runs; stops in background or after a failed read, skips during manual reads.
struct PlacementAutoRefresh: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var scenePhase
    let active: Bool
    let load: WorkspaceLoad
    let query: WorkspaceQuery
    var interval: Duration = .seconds(15)

    private struct Key: Equatable {
        let active: Bool
        let owner: WorkspaceOwner?
        let query: WorkspaceQuery
        let healthy: Bool
        let foreground: Bool
    }

    var body: some View {
        let owner = env.session.workspaceOwner
        Color.clear.frame(height: 0)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            .accessibilityHidden(true)
            .task(id: Key(active: active, owner: owner, query: query, healthy: load.issue == nil, foreground: scenePhase == .active)) {
                guard active, owner != nil, load.issue == nil, scenePhase == .active else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard !Task.isCancelled, env.session.workspaceOwner == owner, load.issue == nil, load.shows(owner) else { return }
                    if load.loading { continue }
                    await load.refresh(env.api, query, owner: owner)
                }
            }
    }
}

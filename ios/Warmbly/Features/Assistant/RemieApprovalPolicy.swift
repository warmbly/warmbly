import Foundation

/// The answers `POST /ai/sessions/:id/approve` takes (handler/ai_agent.go AgentApprove).
enum AgentDecision: String, Sendable {
    case approve
    case deny
    case alwaysAllow = "always_allow"
}

/// What the app may answer for a paused tool; billing actions and anything not exactly identified are never approved.
enum RemieApprovalVerdict: Equatable, Sendable {
    /// Approve (and Always allow, when the server offers it) may be sent.
    case approvable
    /// A charge-bearing or billing action: only Skip.
    case billing
    /// The tool or its target could not be read exactly: only Skip.
    case unidentified
    /// No tool_call_id: the server takes no answer at all; reload the conversation.
    case unanswerable

    var allowsApproval: Bool { self == .approvable }
    var allowsDeny: Bool { self != .unanswerable }

    var explanation: String? {
        switch self {
        case .approvable:
            nil
        case .billing:
            "Purchases, renewals and other billing changes can't be approved in the app, where billing is read-only. Skip tells Remie and lets the conversation continue."
        case .unidentified:
            "The app couldn't tell exactly what this action would do, so it can't be approved here. Skip tells Remie and lets the conversation continue."
        case .unanswerable:
            "This approval arrived incomplete, so the app can't answer it. Reload the conversation to see its current state."
        }
    }
}

enum RemieApprovalPolicy {
    /// Server tool ids that buy, renew or cancel or resume paid things, plus `create_store_quote` (the app stays out of carts).
    static let billingTools: Set<String> = [
        "create_store_quote",
        "place_store_order",
        "set_store_domain_auto_renew",
        "renew_store_domain",
        "cancel_store_mailbox",
        "resume_store_mailbox",
    ]

    /// Tools that call any documented API route; the route decides what they do.
    static let routeTools: Set<String> = ["api_write"]

    /// Store writes that change no purchase: DNS, connection, photos, renaming, removing a connected domain.
    private static let safeStoreWrites: [(method: String?, pattern: [String])] = [
        (nil, ["store", "domains", "*", "dns"]),
        (nil, ["store", "domains", "*", "dns", "**"]),
        (nil, ["store", "domains", "*", "connection"]),
        (nil, ["store", "domains", "*", "connection", "**"]),
        (nil, ["store", "domains", "*", "microsoft-consent"]),
        ("POST", ["store", "domains", "connect"]),
        (nil, ["store", "cloudflare-accounts"]),
        (nil, ["store", "cloudflare-accounts", "**"]),
        ("POST", ["store", "photos"]),
        ("PUT", ["store", "mailboxes", "*", "photo"]),
        ("PATCH", ["store", "mailboxes", "*"]),
        ("DELETE", ["store", "domains", "*"]),
    ]

    /// Route areas whose every write is billing.
    private static let billingAreas: Set<String> = [
        "subscription", "subscriptions", "billing", "balance", "credits", "checkout", "payments",
    ]

    /// Money-moving route segments, matched at any depth so nested agency billing routes are held too.
    private static let billingSegments: Set<String> = [
        "billing", "ai-balance", "checkout", "top-up", "topup", "ai-topup", "auto-topup", "ai-auto-topup",
        "payment-method", "auto-reload", "setup-intent", "change-plan", "renew", "orders", "quotes", "registrant",
    ]

    /// Writes outside those areas that buy, start or end a paid resource (routes.go social group, billing-gated).
    private static let paidWrites: [(method: String?, pattern: [String])] = [
        ("POST", ["social", "connections"]),
        (nil, ["social", "link"]),
        (nil, ["social", "link", "**"]),
        ("DELETE", ["social", "accounts", "*"]),
        // Who pays for a workspace: an agency taking over its billing, or the workspace leaving it.
        ("POST", ["agency", "*", "clients", "attach"]),
        ("POST", ["organization", "agency", "leave"]),
    ]

    /// The only methods `api_write` sends; anything else is not read as a known request.
    private static let methods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE"]

    /// Name words that read as a purchase or billing change, so an unknown tool is held to Skip.
    private static let billingWords: Set<String> = [
        "store", "order", "orders", "quote", "renew", "renewal", "subscription", "subscriptions",
        "billing", "balance", "credit", "credits", "checkout", "payment", "payments", "invoice",
        "plan", "plans", "seat", "seats", "topup", "charge", "purchase", "buy",
    ]

    /// Known tools whose names carry one of those words but change nothing paid.
    private static let knownNonBilling: Set<String> = ["add_store_dns_record", "delete_store_dns_record"]

    /// Tool name prefixes the server registers only for reads (aitools RiskRead), which run without asking.
    private static let readPrefixes = ["get_", "list_", "search_"]

    static func verdict(_ pending: AgentPendingTool) -> RemieApprovalVerdict {
        guard let callID = pending.toolCallID, !callID.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .unanswerable
        }
        guard let tool = pending.toolName, !tool.isEmpty, tool == tool.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return .unidentified
        }
        if billingTools.contains(tool) { return .billing }
        guard pending.risk == "write" || pending.risk == "send" else { return .unidentified }
        if routeTools.contains(tool) { return routeVerdict(pending) }
        // An approval is only ever asked for a change, so a billing-sounding name is held here even with a read prefix.
        if !knownNonBilling.contains(tool), looksLikeBilling(tool) { return .billing }
        return .approvable
    }

    /// The one gate every answer passes, on the card and again in the store.
    static func permits(_ decision: AgentDecision, for pending: AgentPendingTool) -> Bool {
        let verdict = verdict(pending)
        switch decision {
        case .deny:
            return verdict.allowsDeny
        case .approve:
            return verdict.allowsApproval
        case .alwaysAllow:
            return verdict.allowsApproval && offersAlwaysAllow(pending)
        }
    }

    /// The server offers it only to settings managers on write tools that may skip asking.
    static func offersAlwaysAllow(_ pending: AgentPendingTool) -> Bool {
        guard pending.alwaysAllowOffered == true, pending.risk == "write",
              let tool = pending.toolName, !routeTools.contains(tool), !tool.hasPrefix("mcp_") else { return false }
        return verdict(pending).allowsApproval
    }

    /// Whether the app holds this tool to Skip; billing reads like `get_subscription` run without asking.
    static func isBillingTool(_ name: String) -> Bool {
        if billingTools.contains(name) { return true }
        if isReadTool(name) || knownNonBilling.contains(name) { return false }
        return looksLikeBilling(name)
    }

    /// Whether the name is one the server registers for reading only.
    static func isReadTool(_ name: String) -> Bool {
        !billingTools.contains(name) && readPrefixes.contains { name.hasPrefix($0) && name.count > $0.count }
    }

    /// A link that would open a checkout, payment page or the billing and store screens.
    static func isPurchaseLink(_ url: URL) -> Bool {
        let host = (url.host() ?? "").lowercased()
        let paymentHosts = ["stripe.com", "stripe.network", "paypal.com", "paddle.com", "lemonsqueezy.com"]
        if paymentHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
        if host.hasPrefix("checkout.") || host.hasPrefix("billing.") || host.hasPrefix("pay.") { return true }
        let words: Set<String> = ["checkout", "billing", "store", "subscription", "subscriptions", "payment",
                                  "payments", "top-up", "topup", "ai-topup", "auto-topup", "ai-balance", "credits",
                                  "payment-method", "setup-intent", "renew", "invoice", "invoices", "plans", "pricing", "upgrade"]
        return url.pathComponents.contains { words.contains($0.lowercased()) }
    }

    private static func looksLikeBilling(_ tool: String) -> Bool {
        tool.lowercased()
            .split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "." })
            .contains { billingWords.contains(String($0)) }
    }

    // MARK: api_write

    /// Reads `{"method", "path"}` from the full arguments; truncated, unreadable or unusual payloads are never approvable.
    private static func routeVerdict(_ pending: AgentPendingTool) -> RemieApprovalVerdict {
        guard pending.argumentsTruncated != true,
              let raw = pending.arguments, let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = object["path"] as? String else { return .unidentified }
        // A method that is present must be a known verb; absent means the server's default, POST.
        let method: String
        switch object["method"] {
        case nil:
            method = "POST"
        case let value as String:
            method = value.trimmingCharacters(in: .whitespaces).uppercased()
        default:
            return .unidentified
        }
        guard methods.contains(method), let segments = routeSegments(path) else { return .unidentified }
        if method == "GET" {
            // A read never changes anything, but one that mints a checkout or payment session is still held.
            return segments.contains(where: { ["checkout", "setup-intent", "payment-method"].contains($0) }) ? .billing : .approvable
        }
        return isBillingRoute(method: method, segments: segments) ? .billing : .approvable
    }

    /// Lowercased segments without `/api`, `/v1`, query or fragment; nil for other hosts, encoded or control characters, dot segments.
    private static func routeSegments(_ path: String) -> [String]? {
        var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("://"), !trimmed.hasPrefix("//") else { return nil }
        if let cut = trimmed.firstIndex(where: { $0 == "?" || $0 == "#" }) { trimmed = String(trimmed[..<cut]) }
        guard let decoded = trimmed.removingPercentEncoding,
              !decoded.contains("\\"), !decoded.contains("%"), !decoded.contains(";"),
              !decoded.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        var segments = decoded.lowercased().split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if segments.first == "api" { segments.removeFirst() }
        if segments.first == "v1" { segments.removeFirst() }
        guard !segments.isEmpty, !segments.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return segments
    }

    private static func isBillingRoute(method: String, segments: [String]) -> Bool {
        guard let area = segments.first else { return true }
        if billingAreas.contains(area) { return true }
        if segments.contains(where: { billingSegments.contains($0) }) { return true }
        if paidWrites.contains(where: { rule in (rule.method == nil || rule.method == method) && matches(segments, rule.pattern) }) {
            return true
        }
        if area == "store" {
            // Unknown store writes are held to Skip until they are known to change nothing paid.
            return !safeStoreWrites.contains { rule in
                (rule.method == nil || rule.method == method) && matches(segments, rule.pattern)
            }
        }
        return false
    }

    private static func matches(_ segments: [String], _ pattern: [String]) -> Bool {
        if pattern.last == "**" {
            let head = Array(pattern.dropLast())
            return segments.count > head.count && matches(Array(segments.prefix(head.count)), head)
        }
        guard segments.count == pattern.count else { return false }
        return zip(segments, pattern).allSatisfy { $1 == "*" || $0 == $1 }
    }
}

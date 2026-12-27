import Foundation

/// Route vocabulary and limits, mirroring internal/repository/branch_conditions.go.
enum CampaignBranchRules {
    static let maxRoutes = 20
    static let maxConditions = 20
    static let maxWithinDays = 365
    static let maxCaseLabelBytes = 80
    static let defaultWithinDays = 3

    /// How a signal is configured, which decides the operator and the keys it carries.
    enum Shape {
        case window, replyClass, socialState, intent, caseLabel, random, unknown
    }

    struct Signal {
        let id: String
        let label: String
        let group: String
    }

    static let signals: [Signal] = [
        .init(id: "opened", label: "Opened the email", group: "Engagement"),
        .init(id: "clicked", label: "Clicked a link", group: "Engagement"),
        .init(id: "replied", label: "Replied", group: "Engagement"),
        .init(id: "not_opened", label: "Didn't open", group: "Engagement"),
        .init(id: "not_clicked", label: "Didn't click", group: "Engagement"),
        .init(id: "not_replied", label: "Didn't reply", group: "Engagement"),
        .init(id: "reply_positive", label: "Replied: positive", group: "Reply"),
        .init(id: "reply_negative", label: "Replied: negative", group: "Reply"),
        .init(id: "reply_neutral", label: "Replied: neutral", group: "Reply"),
        .init(id: "reply_automated", label: "Auto-reply or out of office", group: "Reply"),
        .init(id: "reply_intent", label: "Reply intent is…", group: "Reply"),
        .init(id: "social_replied", label: "Replied on social", group: "Social"),
        .init(id: "not_social_replied", label: "Didn't reply on social", group: "Social"),
        .init(id: "social_connected", label: "Accepted the LinkedIn invite", group: "Social"),
        .init(id: "not_social_connected", label: "Didn't accept the LinkedIn invite", group: "Social"),
        .init(id: "social_invite_pending", label: "LinkedIn invite still pending", group: "Social"),
        .init(id: "social_open_profile", label: "Has a LinkedIn Open Profile", group: "Social"),
        .init(id: "not_social_open_profile", label: "Has no LinkedIn Open Profile", group: "Social"),
        .init(id: "random", label: "Random split", group: "Split"),
        .init(id: "ai_label", label: "Switch case is…", group: "Split")
    ]

    static let groups = ["Engagement", "Reply", "Social", "Split"]

    /// The intents inbox tagging stores for a human reply (internal/app/inboxtag).
    static let intents: [(String, String)] = [
        ("agreed", "Agreed"), ("wants_info", "Wants info"), ("wants_pricing", "Wants pricing"),
        ("not_now", "Not now"), ("not_interested", "Not interested"), ("wrong_person", "Wrong person"),
        ("opt_out", "Opt out"), ("scheduling", "Scheduling"), ("in_progress", "In progress"),
        ("question_answered", "Question answered"), ("unclear", "Unclear")
    ]

    static let channels: [(String, String)] = [
        ("linkedin", "LinkedIn"), ("instagram", "Instagram"), ("whatsapp", "WhatsApp"),
        ("telegram", "Telegram"), ("facebook", "Facebook")
    ]

    /// Fields the instant path can fire on (fieldBelongsToEvent and the web's INSTANT_CAPABLE_FIELDS).
    static let instantFields: Set<String> = [
        "reply_positive", "reply_negative", "reply_neutral", "reply_automated", "reply_intent", "opened", "clicked"
    ]

    static let knownOperators: Set<String> = ["within_days", "ever", "always", "chance", "is"]
    /// Rule keys this editor writes; anything else rides along untouched.
    static let ruleKeys: Set<String> = ["field", "operator", "value", "label", "channel"]

    static func shape(_ field: String) -> Shape {
        switch field {
        case "opened", "clicked", "replied", "not_opened", "not_clicked", "not_replied",
             "social_connected", "not_social_connected", "social_replied", "not_social_replied": .window
        case "reply_positive", "reply_negative", "reply_neutral", "reply_automated": .replyClass
        case "social_invite_pending", "social_open_profile", "not_social_open_profile": .socialState
        case "reply_intent": .intent
        case "ai_label": .caseLabel
        case "random": .random
        default: .unknown
        }
    }

    static func label(_ field: String) -> String {
        signals.first { $0.id == field }?.label ?? (field.isEmpty ? "No signal" : field.workspaceLabel)
    }

    static func intentLabel(_ value: String) -> String {
        intents.first { $0.0 == value }?.1 ?? value
    }

    static func channelLabel(_ value: String) -> String {
        channels.first { $0.0 == value }?.1 ?? value
    }

    static func validIntent(_ value: String) -> Bool {
        (1...32).contains(value.unicodeScalars.count)
            && value.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || $0 == "_" }
    }

    static func number(_ rule: WorkspaceDocument) -> Int? {
        guard let value = rule["value"], case .number = value else { return nil }
        return Int(value.text)
    }

    /// Why the server would refuse this rule, nil when it accepts it. An unknown signal is left to the server.
    static func issue(_ rule: WorkspaceDocument) -> String? {
        let field = rule.text("field")
        let op = rule.text("operator")
        let kind = shape(field)
        if field.isEmpty { return String(localized: "Choose a signal.") }
        if kind == .unknown { return nil }
        guard knownOperators.contains(op) else { return String(localized: "Choose when this is checked.") }
        if op == "within_days", !(1...maxWithinDays).contains(number(rule) ?? 0) {
            return String(localized: "Enter a window of 1 to \(maxWithinDays) days.")
        }
        switch kind {
        case .random:
            if op != "chance" || !(1...99).contains(number(rule) ?? 0) { return String(localized: "Enter a share of 1 to 99%.") }
        case .caseLabel:
            let label = rule.text("label").trimmedField
            if op != "is" || label.isEmpty { return String(localized: "Choose the case this route takes.") }
            if label.utf8.count > maxCaseLabelBytes { return String(localized: "A case name is at most \(maxCaseLabelBytes) characters.") }
        case .intent:
            if op != "is" || !validIntent(rule.text("label")) { return String(localized: "Choose a reply intent.") }
        default:
            if op == "is" || op == "chance" { return String(localized: "Choose when this is checked.") }
        }
        let channel = rule.text("channel")
        if !channel.isEmpty, !field.hasSuffix("social_replied") || !channels.contains(where: { $0.0 == channel }) {
            return String(localized: "Only a social reply can name a network, and it has to be one Warmbly supports.")
        }
        return nil
    }

    static func routeIssue(_ route: WorkspaceDocument) -> String? {
        let rules = route.rows("conditions")
        if rules.count > maxConditions { return String(localized: "A route takes at most \(maxConditions) conditions.") }
        return rules.lazy.compactMap { issue($0) }.first
    }

    static func issues(routes: [WorkspaceDocument]) -> [String] {
        var out: [String] = []
        if routes.count > maxRoutes { out.append(String(localized: "A step takes at most \(maxRoutes) routes.")) }
        for (index, route) in routes.enumerated() {
            if let issue = routeIssue(route) { out.append(String(localized: "Route \(index + 1): \(issue)")) }
        }
        return out
    }

    /// A rule moved to another signal: keys it no longer uses go, extra keys stay, compatible values carry over.
    static func converted(_ rule: WorkspaceDocument, to field: String, cases: [String]) -> WorkspaceDocument {
        var next = rule.filter { !ruleKeys.contains($0.key) }
        next["field"] = .string(field)
        let value = number(rule)
        let label = rule.text("label")
        switch shape(field) {
        case .window:
            let op = rule.text("operator")
            if op == "ever" || op == "always" {
                next["operator"] = .string(op)
            } else {
                next["operator"] = .string("within_days")
                next["value"] = .integer((1...maxWithinDays).contains(value ?? 0) ? value ?? defaultWithinDays : defaultWithinDays)
            }
            if field.hasSuffix("social_replied"), let channel = rule["channel"] { next["channel"] = channel }
        case .random:
            next["operator"] = .string("chance")
            next["value"] = .integer((1...99).contains(value ?? 0) ? value ?? 50 : 50)
        case .replyClass, .socialState:
            next["operator"] = .string("ever")
        case .intent:
            next["operator"] = .string("is")
            next["label"] = .string(validIntent(label) ? label : "agreed")
        case .caseLabel:
            next["operator"] = .string("is")
            next["label"] = .string(label.trimmedField.isEmpty ? cases.first ?? "" : label)
        case .unknown:
            next = rule
            next["field"] = .string(field)
        }
        return next
    }

    static func summary(_ rule: WorkspaceDocument) -> String {
        let field = rule.text("field")
        switch shape(field) {
        case .random: return String(localized: "\(number(rule) ?? 0)% at random")
        case .intent: return String(localized: "Intent: \(intentLabel(rule.text("label")))")
        case .caseLabel: return String(localized: "Case “\(rule.text("label").trimmedField)”")
        case .replyClass, .socialState, .unknown: return label(field)
        case .window:
            var text = label(field)
            let channel = rule.text("channel")
            if !channel.isEmpty { text += String(localized: " on \(channelLabel(channel))") }
            if rule.text("operator") == "within_days" { text += String(localized: " within \(number(rule) ?? 0)d") }
            return text
        }
    }

    static func instantCapable(_ route: WorkspaceDocument) -> Bool {
        route.rows("conditions").contains { instantFields.contains($0.text("field")) }
    }

    /// The saved value the server acts on: absent means on.
    static func instantEffective(_ route: WorkspaceDocument) -> Bool {
        route["instant"] != .bool(false)
    }

    enum Target: Equatable {
        case stop, empty, step(String), missing(String)
    }

    static func target(_ route: WorkspaceDocument, among steps: [CampaignStep]) -> Target {
        guard let value = route["target_step_id"], case .string(let id) = value else { return .stop }
        if id.isEmpty { return .empty }
        return steps.contains { $0.id == id } ? .step(id) : .missing(id)
    }

    static func targetText(_ target: Target, among steps: [CampaignStep]) -> String {
        switch target {
        case .stop: return String(localized: "Stop")
        case .empty: return String(localized: "No step chosen (stops)")
        case .missing: return String(localized: "Missing step (stops)")
        case .step(let id):
            guard let step = steps.first(where: { $0.id == id }) else { return id }
            return "\(step.position ?? 0). \(StepMeta.title(step))"
        }
    }

    static func routeSummary(_ route: WorkspaceDocument, among steps: [CampaignStep]) -> String {
        let rules = route.rows("conditions")
        let match = rules.isEmpty ? String(localized: "Everyone else") : rules.map { summary($0) }.joined(separator: " + ")
        var text = match + " → " + targetText(target(route, among: steps), among: steps)
        if instantCapable(route) && instantEffective(route) { text += String(localized: " · instant") }
        return text
    }

    /// Routes a contact can never reach, checked in the declared order the scheduler uses.
    static func hidden(routes: [WorkspaceDocument]) -> [String] {
        guard let first = routes.firstIndex(where: { $0.rows("conditions").isEmpty }), first + 1 < routes.count else { return [] }
        let later = routes.count - first - 1
        return [String(localized: "Route \(first + 1) has no conditions, so everyone who gets that far takes it and the \(later) route(s) after it are never checked. Move it last to make it the fallback.")]
    }

    /// Switch cases with no route of their own yet, compared the way the server does (trimmed, case-insensitive).
    static func unroutedCases(_ cases: [String], routes: [WorkspaceDocument]) -> [String] {
        let routed = Set(routes.flatMap { $0.rows("conditions") }
            .filter { $0.text("field") == "ai_label" }
            .map { $0.text("label").trimmedField.lowercased() })
        return cases.map(\.trimmedField).filter { !$0.isEmpty && !routed.contains($0.lowercased()) }
    }
}

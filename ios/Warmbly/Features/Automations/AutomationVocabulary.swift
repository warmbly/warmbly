import SwiftUI

/// Triggers, conditions and actions as web `automations/meta.ts` and backend `models.Capabilities()` define them, so the app offers only what the server accepts.
enum AutomationVocabulary {
    // MARK: Triggers

    static let triggers: [String] = [
        "campaign.reply_received", "contact.created", "form.submitted", "meeting.booked", "meeting.rescheduled",
        "meeting.canceled", "campaign.email_bounced", "campaign.unsubscribed", "warmup.health_changed",
        "deliverability.complaint", "inbound.webhook", "campaign.action"
    ]

    static let triggerLabels: [String: String] = [
        "campaign.reply_received": "Prospect replies",
        "contact.created": "Contact created",
        "form.submitted": "Form submitted",
        "campaign.email_bounced": "Email bounces",
        "campaign.unsubscribed": "Contact unsubscribes",
        "warmup.health_changed": "Warmup health changes",
        "deliverability.complaint": "Spam complaint",
        "deliverability.bounce": "Deliverability bounce",
        "meeting.booked": "Meeting booked",
        "meeting.rescheduled": "Meeting rescheduled",
        "meeting.canceled": "Meeting canceled",
        "campaign.action": "Launched by a campaign step",
        "inbound.webhook": "Inbound webhook"
    ]

    static func triggerLabel(_ event: String) -> String {
        if event.isEmpty { return "Choose a trigger" }
        return triggerLabels[event] ?? event
    }

    static func triggerSymbol(_ event: String) -> String {
        switch event {
        case "campaign.reply_received": "arrowshape.turn.up.left"
        case "contact.created": "person.badge.plus"
        case "form.submitted": "list.bullet.rectangle"
        case "meeting.booked", "meeting.rescheduled", "meeting.canceled": "calendar"
        case "campaign.email_bounced", "deliverability.bounce": "exclamationmark.arrow.triangle.2.circlepath"
        case "campaign.unsubscribed": "person.badge.minus"
        case "warmup.health_changed": "flame"
        case "deliverability.complaint": "hand.raised"
        case "inbound.webhook": "antenna.radiowaves.left.and.right"
        case "campaign.action": "megaphone"
        default: "bolt"
        }
    }

    static func triggerHint(_ event: String) -> String? {
        switch event {
        case "inbound.webhook": "Runs when another system posts JSON to this automation's private URL. The body's keys become the variables."
        case "campaign.action": "Never fires on its own. A campaign's Run automation step launches it for each contact."
        case "campaign.reply_received": "Runs for each reply to a campaign email, with the reply's intent and inbox tagging."
        default: nil
        }
    }

    static func carriesThread(_ event: String) -> Bool { event == "campaign.reply_received" }
    static func supportsIntentFilter(_ event: String) -> Bool { event == "campaign.reply_received" }

    // MARK: Condition fields

    enum ValueType { case string, number, bool, choice, list }

    struct Field: Identifiable {
        let key: String
        let label: String
        let type: ValueType
        var options: [(String, String)] = []
        let defaultOperator: String
        var suggestions: [String] = []
        var id: String { key }
    }

    static let replyIntents: [(String, String)] = [
        ("positive", "Positive"), ("question", "Question"), ("neutral", "Neutral"), ("negative", "Negative"),
        ("out_of_office", "Out of office"), ("automated", "Automated")
    ]

    static let aiIntents: [(String, String)] = [
        ("agreed", "Agreed"), ("wants_info", "Wants info"), ("wants_pricing", "Wants pricing"), ("not_now", "Not now"),
        ("not_interested", "Not interested"), ("wrong_person", "Wrong person"), ("opt_out", "Opt out"),
        ("scheduling", "Scheduling"), ("in_progress", "In progress"), ("question_answered", "Question answered"),
        ("unclear", "Unclear")
    ]

    static let inboxKinds: [(String, String)] = [
        ("human_reply", "Human reply"), ("auto_reply_ooo", "Out of office"), ("auto_reply_ticket", "Auto-reply"),
        ("cold_inbound", "Sales pitch"), ("internal", "Internal")
    ]

    static let inboxLabels = [
        "Interested", "Meeting", "Pricing", "Question", "Update", "Not now", "Not interested", "Wrong person",
        "Unsubscribe", "Legal threat", "Out of office", "Auto-reply", "Sales pitch", "Needs review"
    ]

    static let warmupStates: [(String, String)] = [
        ("healthy", "Healthy"), ("watch", "Watch"), ("throttled", "Throttled"), ("quarantined", "Quarantined"), ("blocked", "Blocked")
    ]

    static let contactSources: [(String, String)] = [
        ("manual", "Added manually"), ("campaign", "Added from a campaign"), ("api", "API"), ("form", "Form submission"),
        ("automation", "Automation"), ("ai_assistant", "Remie")
    ]

    private static let meetingFields: [Field] = [
        .init(key: "source", label: "Source", type: .string, defaultOperator: "equals"),
        .init(key: "invitee_email", label: "Invitee email", type: .string, defaultOperator: "contains"),
        .init(key: "event_name", label: "Meeting name", type: .string, defaultOperator: "contains"),
        .init(key: "contact_id", label: "Matched contact", type: .string, defaultOperator: "exists")
    ]

    private static let deliverabilityFields: [Field] = [
        .init(key: "event_type", label: "Event type", type: .string, defaultOperator: "equals"),
        .init(key: "provider", label: "Provider", type: .string, defaultOperator: "equals"),
        .init(key: "reason", label: "Reason", type: .string, defaultOperator: "contains"),
        .init(key: "contact_email", label: "Contact email", type: .string, defaultOperator: "contains"),
        .init(key: "campaign_id", label: "From a campaign", type: .string, defaultOperator: "exists")
    ]

    private static let genericFields: [Field] = [
        .init(key: "contact_email", label: "Contact email", type: .string, defaultOperator: "contains"),
        .init(key: "contact_id", label: "Matched contact", type: .string, defaultOperator: "exists")
    ]

    static func fields(for trigger: String) -> [Field] {
        switch trigger {
        case "contact.created":
            return [
                .init(key: "source", label: "Source", type: .choice, options: contactSources, defaultOperator: "equals"),
                .init(key: "source_detail", label: "Source detail", type: .string, defaultOperator: "contains"),
                .init(key: "contact_email", label: "Contact email", type: .string, defaultOperator: "contains"),
                .init(key: "company", label: "Company", type: .string, defaultOperator: "contains"),
                .init(key: "phone", label: "Phone", type: .string, defaultOperator: "exists"),
                .init(key: "subscribed", label: "Subscribed", type: .bool, defaultOperator: "is_true")
            ]
        case "form.submitted":
            return [
                .init(key: "form_name", label: "Form", type: .string, defaultOperator: "equals"),
                .init(key: "contact_email", label: "Contact email", type: .string, defaultOperator: "contains"),
                .init(key: "company", label: "Company", type: .string, defaultOperator: "contains"),
                .init(key: "source_url", label: "Page URL", type: .string, defaultOperator: "contains"),
                .init(key: "campaign_id", label: "From a campaign", type: .string, defaultOperator: "exists"),
                .init(key: "contact_id", label: "Matched contact", type: .string, defaultOperator: "exists")
            ]
        case "campaign.reply_received":
            return [
                .init(key: "intent", label: "Reply intent (keywords)", type: .choice, options: replyIntents, defaultOperator: "equals"),
                .init(key: "confidence", label: "Keyword confidence", type: .number, defaultOperator: "gte"),
                .init(key: "ai_labels", label: "Inbox tagging labels", type: .list, defaultOperator: "contains", suggestions: inboxLabels),
                .init(key: "ai_intent", label: "Inbox tagging intent", type: .choice, options: aiIntents, defaultOperator: "equals"),
                .init(key: "ai_intent_confidence", label: "Inbox tagging intent confidence", type: .number, defaultOperator: "gte"),
                .init(key: "ai_kind", label: "Inbox tagging kind", type: .choice, options: inboxKinds, defaultOperator: "equals"),
                .init(key: "ai_relevance", label: "Inbox tagging relevance", type: .number, defaultOperator: "gte"),
                .init(key: "ai_needs_review", label: "Inbox tagging needs review", type: .bool, defaultOperator: "is_true"),
                .init(key: "contact_email", label: "Contact email", type: .string, defaultOperator: "contains"),
                .init(key: "subject", label: "Subject", type: .string, defaultOperator: "contains"),
                .init(key: "contact_id", label: "Matched contact", type: .string, defaultOperator: "exists")
            ]
        case "meeting.booked", "meeting.rescheduled", "meeting.canceled": return meetingFields
        case "campaign.email_bounced", "deliverability.bounce", "deliverability.complaint": return deliverabilityFields
        case "campaign.unsubscribed":
            return [
                .init(key: "source", label: "Unsubscribe source", type: .string, defaultOperator: "equals"),
                .init(key: "contact_email", label: "Contact email", type: .string, defaultOperator: "contains"),
                .init(key: "campaign_id", label: "From a campaign", type: .string, defaultOperator: "exists")
            ]
        case "warmup.health_changed":
            return [
                .init(key: "new_state", label: "New state", type: .choice, options: warmupStates, defaultOperator: "equals"),
                .init(key: "previous_state", label: "Previous state", type: .choice, options: warmupStates, defaultOperator: "equals"),
                .init(key: "email", label: "Mailbox", type: .string, defaultOperator: "contains")
            ]
        case "campaign.action":
            return [
                .init(key: "contact_email", label: "Contact email", type: .string, defaultOperator: "contains"),
                .init(key: "company", label: "Company", type: .string, defaultOperator: "contains"),
                .init(key: "campaign_id", label: "From a campaign", type: .string, defaultOperator: "exists"),
                .init(key: "contact_id", label: "Matched contact", type: .string, defaultOperator: "exists")
            ]
        default: return genericFields
        }
    }

    static func field(_ trigger: String, _ key: String) -> Field? { fields(for: trigger).first { $0.key == key } }

    static let operatorLabels: [String: String] = [
        "equals": "is", "not_equals": "is not", "contains": "contains", "gte": "≥", "lte": "≤",
        "exists": "is present", "is_true": "is true", "chance": "% of the time"
    ]

    static func operators(for type: ValueType) -> [String] {
        switch type {
        case .number: ["gte", "lte", "equals", "exists"]
        case .choice: ["equals", "not_equals", "exists"]
        case .bool: ["is_true", "exists"]
        case .list: ["contains", "exists"]
        case .string: ["equals", "not_equals", "contains", "exists"]
        }
    }

    static func isConfidence(_ key: String) -> Bool { key == "confidence" || key == "ai_intent_confidence" }

    /// A fresh condition for a picked field: the random split, AI question, expression, or a field test.
    static func condition(for choice: String, trigger: String) -> WorkspaceDocument {
        switch choice {
        case "__random__": return ["field": .string("random"), "operator": .string("chance"), "value": .integer(50)]
        case "__expression__": return ["field": .string("expression"), "operator": .string(""), "expression": .string("")]
        case "__ai__": return ["field": .string("ai"), "operator": .string(""), "prompt": .string("")]
        default:
            let op = field(trigger, choice)?.defaultOperator ?? "equals"
            return ["field": .string("field"), "key": .string(choice), "operator": .string(op)]
        }
    }

    static func defaultCondition(trigger: String) -> WorkspaceDocument {
        condition(for: fields(for: trigger).first?.key ?? "__random__", trigger: trigger)
    }

    /// The picker value of a saved condition; legacy semantic fields keep their own name.
    static func conditionChoice(_ rule: WorkspaceDocument) -> String {
        switch rule.text("field") {
        case "random": "__random__"
        case "expression": "__expression__"
        case "ai": "__ai__"
        case "field": rule.text("key")
        default: rule.text("field")
        }
    }

    static let legacyConditionFields: [String: String] = [
        "intent": "Reply intent (legacy)", "confidence": "Confidence (legacy)", "source": "Source (legacy)",
        "has_contact": "Has a contact (legacy)"
    ]

    private static func pretty(_ key: String) -> String {
        var text = key
        if text.hasPrefix("ai_") { text = "AI " + text.dropFirst(3) }
        return text.replacingOccurrences(of: "_", with: " ")
    }

    private static func optionLabel(_ key: String, _ value: String) -> String {
        let pools: [[(String, String)]] = [
            key == "ai_intent" ? aiIntents : [], key == "ai_kind" ? inboxKinds : [], replyIntents, warmupStates,
            key == "source" ? contactSources : []
        ]
        for pool in pools { if let hit = pool.first(where: { $0.0 == value }) { return hit.1 } }
        return value.isEmpty ? "…" : value
    }

    private static func percent(_ value: WorkspaceValue?) -> String {
        let number = Double(value?.text ?? "") ?? 0
        return "\(Int((number * 100).rounded()))%"
    }

    private static func clipped(_ text: String) -> String {
        let trimmed = text.trimmedField
        return trimmed.count > 34 ? String(trimmed.prefix(34)) + "…" : trimmed
    }

    /// The short summary a condition card shows.
    static func conditionLabel(_ rule: WorkspaceDocument) -> String {
        let op = rule.text("operator")
        switch rule.text("field") {
        case "": return "Set a condition"
        case "random": return "\(rule.int("value", 50))% random"
        case "expression":
            let text = clipped(rule.text("expression"))
            return text.isEmpty ? "Set an expression" : "if " + text
        case "ai":
            let text = clipped(rule.text("prompt"))
            return text.isEmpty ? "Ask AI a question" : "AI: " + text
        case "field":
            let key = rule.text("key")
            if op == "exists" { return "\(pretty(key)) is present" }
            if op == "is_true" { return "\(pretty(key)) is true" }
            let symbol = operatorLabels[op] ?? op
            if isConfidence(key) { return "\(pretty(key)) \(symbol) \(percent(rule["value"]))" }
            let value = rule["value"]?.strings.joined(separator: ", ") ?? ""
            return "\(pretty(key)) \(symbol) \(optionLabel(key, value.isEmpty ? rule.text("value") : value))"
        case "confidence": return "confidence ≥ \(percent(rule["value"]))"
        case "has_contact": return "has a contact"
        case "intent": return "intent is \(optionLabel("intent", rule.text("value")))"
        case "source": return "source is \(rule.text("value", "…"))"
        default: return rule.text("field")
        }
    }

    // MARK: Variables and samples

    static func variables(for trigger: String) -> [String] {
        switch trigger {
        case "contact.created":
            ["contact_email", "contact_id", "first_name", "last_name", "company", "phone", "source", "source_detail", "subscribed"]
        case "form.submitted":
            ["contact_email", "contact_id", "first_name", "last_name", "company", "phone", "form_name", "form_id", "submission_id", "source_url", "campaign_id"]
        case "campaign.reply_received":
            ["contact_email", "contact_id", "campaign_id", "intent", "confidence", "subject", "snippet", "ai_labels", "ai_intent",
             "ai_intent_confidence", "ai_kind", "ai_relevance", "ai_needs_review"]
        case "meeting.booked", "meeting.rescheduled":
            ["invitee_name", "invitee_email", "event_name", "scheduled_for", "join_url", "source", "contact_id"]
        case "meeting.canceled": ["invitee_name", "invitee_email", "event_name", "scheduled_for", "source", "contact_id"]
        case "campaign.email_bounced", "deliverability.bounce", "deliverability.complaint":
            ["contact_email", "campaign_id", "contact_id", "event_type", "provider", "reason"]
        case "campaign.unsubscribed": ["contact_email", "contact_id", "campaign_id", "source"]
        case "warmup.health_changed": ["email", "new_state", "previous_state", "reason"]
        case "campaign.action": ["contact_email", "contact_id", "campaign_id", "campaign_name", "first_name", "last_name", "company", "phone"]
        case "inbound.webhook": []
        default: ["contact_email", "contact_id"]
        }
    }

    /// A realistic event for the dry run, mirroring the server's `sampleEventData`.
    static func sample(for trigger: String) -> WorkspaceDocument {
        var base: WorkspaceDocument = [
            "contact_email": .string("jane@example.com"), "contact_id": .string("00000000-0000-0000-0000-000000000001"),
            "campaign_id": .string("00000000-0000-0000-0000-000000000002"), "campaign_name": .string("Q3 Outbound"),
            "first_name": .string("Jane"), "last_name": .string("Doe"), "company": .string("Example Inc")
        ]
        switch trigger {
        case "campaign.reply_received":
            base["intent"] = .string("positive")
            base["confidence"] = .number(Decimal(string: "0.92") ?? 0)
            base["subject"] = .string("Re: quick question")
            base["snippet"] = .string("Sure, let's talk next week.")
            base["ai_kind"] = .string("human_reply")
            base["ai_intent"] = .string("scheduling")
            base["ai_intent_confidence"] = .number(Decimal(string: "0.91") ?? 0)
            base["ai_labels"] = .strings(["Meeting", "Interested"])
            base["ai_relevance"] = .integer(82)
            base["ai_needs_review"] = .bool(false)
        case "meeting.booked", "meeting.rescheduled", "meeting.canceled":
            base["source"] = .string("calendly")
            base["invitee_email"] = .string("jane@example.com")
            base["invitee_name"] = .string("Jane Doe")
            base["event_name"] = .string("Intro call")
            base["scheduled_for"] = .string("2026-07-01T15:00:00Z")
            base["join_url"] = .string("https://example.com/join/abc")
        case "campaign.email_bounced", "deliverability.bounce", "deliverability.complaint":
            base["event_type"] = .string("bounce")
            base["provider"] = .string("ses")
            base["reason"] = .string("mailbox full")
        case "warmup.health_changed":
            base["email"] = .string("sender@example.com")
            base["new_state"] = .string("watch")
            base["previous_state"] = .string("healthy")
            base["reason"] = .string("spam placement rising")
        case "contact.created":
            base["campaign_id"] = nil
            base["campaign_name"] = nil
            base["phone"] = .string("+1 555 0100")
            base["subscribed"] = .bool(true)
            base["source"] = .string("form")
            base["source_detail"] = .string("Demo request")
        case "form.submitted":
            base["campaign_name"] = nil
            base["form_id"] = .string("00000000-0000-0000-0000-000000000003")
            base["form_name"] = .string("Demo request")
            base["submission_id"] = .string("00000000-0000-0000-0000-000000000004")
            base["phone"] = .string("+1 555 0100")
            base["source_url"] = .string("https://example.com/pricing")
        case "inbound.webhook":
            return ["email": .string("jane@example.com"), "name": .string("Jane Doe")]
        default: break
        }
        return base
    }

    // MARK: Actions

    static let nativeActions = [
        "warmbly.upsert_contact", "warmbly.add_to_campaign", "warmbly.add_tag", "warmbly.remove_tag", "warmbly.create_task",
        "warmbly.create_deal", "warmbly.move_deal_stage", "warmbly.unsubscribe", "warmbly.run_automation",
        "warmbly.label_email", "warmbly.set_variables", "warmbly.fire_event", "warmbly.ai_step", "warmbly.ai_switch"
    ]

    /// The closed set an agent-mode AI step may call; it cannot express a send by construction.
    static let agentActions = [
        "warmbly.add_tag", "warmbly.remove_tag", "warmbly.create_task", "warmbly.create_deal", "warmbly.move_deal_stage",
        "warmbly.label_email", "warmbly.set_variables", "warmbly.unsubscribe"
    ]

    /// Which actions each connection provider runs (`models.ProviderSupportsAction`).
    static let providerActions: [String: [String]] = [
        "hubspot": ["hubspot.upsert_contact"], "salesforce": ["salesforce.upsert_contact"],
        "pipedrive": ["pipedrive.upsert_person"], "close": ["close.upsert_lead"], "slack": ["slack.notify"],
        "discord": ["discord.notify"], "zapier": ["webhook.ping"], "make": ["webhook.ping"], "n8n": ["webhook.ping"],
        "clay": ["clay.send_row"]
    ]

    static let providerLabels: [String: String] = [
        "hubspot": "HubSpot", "salesforce": "Salesforce", "pipedrive": "Pipedrive", "close": "Close", "slack": "Slack",
        "discord": "Discord", "zapier": "Zapier", "make": "Make", "n8n": "n8n", "clay": "Clay"
    ]

    static let actionLabels: [String: String] = [
        "slack.notify": "Send a Slack message", "discord.notify": "Send a Discord message",
        "hubspot.upsert_contact": "Create or update HubSpot contact", "pipedrive.upsert_person": "Create or update Pipedrive person",
        "salesforce.upsert_contact": "Create or update Salesforce record", "close.upsert_lead": "Create or update Close lead",
        "webhook.ping": "Send a webhook", "clay.send_row": "Send a row to Clay",
        "warmbly.add_tag": "Add a label", "warmbly.remove_tag": "Remove a label", "warmbly.create_task": "Create a task",
        "warmbly.create_deal": "Create a deal", "warmbly.move_deal_stage": "Move the deal stage",
        "warmbly.unsubscribe": "Unsubscribe the contact", "warmbly.run_automation": "Run another automation",
        "warmbly.label_email": "Label the conversation", "warmbly.set_variables": "Set variables",
        "warmbly.fire_event": "Fire event", "warmbly.upsert_contact": "Create or update contact",
        "warmbly.add_to_campaign": "Add to campaign", "warmbly.ai_step": "AI step", "warmbly.ai_switch": "AI switch"
    ]

    static let actionDescriptions: [String: String] = [
        "warmbly.add_tag": "Add a label to the contact.",
        "warmbly.remove_tag": "Remove a label from the contact.",
        "warmbly.create_task": "Open a CRM task for the contact.",
        "warmbly.create_deal": "Create a CRM deal for the contact.",
        "warmbly.move_deal_stage": "Move the contact's open deal to another stage.",
        "warmbly.unsubscribe": "Unsubscribe the contact from the campaign.",
        "warmbly.run_automation": "Launch another automation with this event's data.",
        "warmbly.label_email": "Label the conversation the contact replied on.",
        "warmbly.set_variables": "Compute named values from templates for later steps to reuse.",
        "warmbly.fire_event": "Publish a custom event your app receives over the API websocket.",
        "warmbly.upsert_contact": "Create a contact from the event, or enrich the one with that email, then label it and enrol it.",
        "warmbly.add_to_campaign": "Enrol the contact in a campaign. Sending still follows the campaign's mailboxes, caps and spacing.",
        "warmbly.ai_step": "An agent that takes reversible actions, or a single classify, extract or generate. Charged by usage.",
        "warmbly.ai_switch": "Route the event: AI picks one of your cases (charged by usage), or match a value for free.",
        "clay.send_row": "Add the event as a row in a Clay table."
    ]

    static func actionLabel(_ action: String) -> String {
        if action.isEmpty { return "Choose an action" }
        return actionLabels[action] ?? action.replacingOccurrences(of: ".", with: " · ").workspaceLabel
    }

    static func actionSymbol(_ action: String) -> String {
        switch action {
        case "warmbly.add_tag", "warmbly.remove_tag": "tag"
        case "warmbly.label_email": "tag.circle"
        case "warmbly.create_task": "checkmark.square"
        case "warmbly.create_deal", "warmbly.move_deal_stage", "hubspot.upsert_contact", "pipedrive.upsert_person",
             "salesforce.upsert_contact", "close.upsert_lead": "briefcase"
        case "warmbly.unsubscribe": "person.badge.minus"
        case "warmbly.run_automation": "bolt"
        case "warmbly.set_variables": "wand.and.stars"
        case "warmbly.fire_event", "webhook.ping", "clay.send_row": "paperplane"
        case "warmbly.upsert_contact": "person.badge.plus"
        case "warmbly.add_to_campaign": "megaphone"
        case "warmbly.ai_step": "sparkles"
        case "warmbly.ai_switch": "arrow.triangle.branch"
        case "slack.notify", "discord.notify": "message"
        default: "bolt.horizontal"
        }
    }

    static func actionTone(_ action: String) -> Tone {
        switch action {
        case "warmbly.ai_step", "warmbly.ai_switch": .indigo
        case "warmbly.unsubscribe": .rose
        case "warmbly.remove_tag", "warmbly.set_variables": .amber
        case "warmbly.add_tag", "warmbly.upsert_contact", "close.upsert_lead": .emerald
        case "hubspot.upsert_contact": .orange
        default: .sky
        }
    }

    static func isNative(_ action: String) -> Bool { action.hasPrefix("warmbly.") }
    static func isAI(_ action: String) -> Bool { action == "warmbly.ai_step" || action == "warmbly.ai_switch" }

    /// A new action node's starting config, the same as the dashboard's.
    static func defaultConfig(_ action: String, trigger: String) -> WorkspaceDocument {
        switch action {
        case "warmbly.ai_step": return ["mode": .string("agent")]
        case "warmbly.ai_switch": return ["switch_on": .string("ai"), "cases": .strings(["interested", "not interested"])]
        case "warmbly.upsert_contact":
            let vars = variables(for: trigger)
            let email = vars.contains("contact_email") ? "{{.contact_email}}" : vars.contains("invitee_email") ? "{{.invitee_email}}" : "{{.email}}"
            return ["email": .string(email), "if_exists": .string("update")]
        default: return [:]
        }
    }

    // MARK: Templates

    struct Template: Identifiable {
        let id: String
        let name: String
        let summary: String
        let trigger: String
        let graph: WorkspaceDocument
    }

    private static func node(_ id: String, _ type: String, y: Int, _ extra: WorkspaceDocument = [:]) -> WorkspaceValue {
        .object(["id": .string(id), "type": .string(type), "x": .integer(0), "y": .integer(y)].merging(extra) { $1 })
    }

    private static func edge(_ id: String, _ source: String, _ target: String, _ when: String = "") -> WorkspaceValue {
        .object(["id": .string(id), "source": .string(source), "target": .string(target), "when": .string(when)])
    }

    private static let positiveIntent: WorkspaceDocument = [
        "field": .string("field"), "key": .string("intent"), "operator": .string("equals"), "value": .string("positive")
    ]

    static let templates: [Template] = [
        .init(id: "tag-hot-replies", name: "Tag hot replies", summary: "When a prospect replies positively, label the contact.",
              trigger: "campaign.reply_received", graph: [
                "nodes": .array([node("trigger", "trigger", y: 0), node("c1", "condition", y: 150, ["condition": .object(positiveIntent)]),
                                 node("a1", "action", y: 300, ["action": .string("warmbly.add_tag"), "config": .object([:])])]),
                "edges": .array([edge("e1", "trigger", "c1"), edge("e2", "c1", "a1", "true")])
              ]),
        .init(id: "deal-on-meeting", name: "Deal on meeting booked", summary: "When a meeting is booked, open a CRM deal for the contact.",
              trigger: "meeting.booked", graph: [
                "nodes": .array([node("trigger", "trigger", y: 0),
                                 node("a1", "action", y: 150, ["action": .string("warmbly.create_deal"),
                                                               "config": .object(["deal_name": .string("{{.invitee_name}} - {{.event_name}}")])])]),
                "edges": .array([edge("e1", "trigger", "a1")])
              ]),
        .init(id: "unsubscribe-on-bounce", name: "Unsubscribe on bounce",
              summary: "When an email hard-bounces, unsubscribe the contact to protect deliverability.",
              trigger: "campaign.email_bounced", graph: [
                "nodes": .array([node("trigger", "trigger", y: 0),
                                 node("a1", "action", y: 150, ["action": .string("warmbly.unsubscribe"), "config": .object([:])])]),
                "edges": .array([edge("e1", "trigger", "a1")])
              ]),
        .init(id: "slack-positive-reply", name: "Slack on positive reply",
              summary: "Ping a Slack channel when a prospect replies positively. Pick your Slack connection.",
              trigger: "campaign.reply_received", graph: [
                "nodes": .array([node("trigger", "trigger", y: 0), node("c1", "condition", y: 150, ["condition": .object(positiveIntent)]),
                                 node("a1", "action", y: 300, ["action": .string("slack.notify"),
                                                               "config": .object(["message_template": .string("Positive reply from {{.contact_email}}")])])]),
                "edges": .array([edge("e1", "trigger", "c1"), edge("e2", "c1", "a1", "true")])
              ])
    ]

    // MARK: Expression reference

    struct Snippet: Identifiable {
        let code: String
        let label: String
        var note: String?
        var id: String { code }
    }

    static let reference: [(String, [Snippet])] = [
        ("Variables", [
            .init(code: "{{.contact_email}}", label: "Event variable", note: "The leading dot is required. Unknown keys render empty."),
            .init(code: "{{.confidence}}", label: "Reply confidence", note: "Stays numeric, so gt, lt and eq work.")
        ]),
        ("Conditions", [
            .init(code: "{{if .company}}…{{end}}", label: "Only when the field is set"),
            .init(code: #"{{if eq .intent "positive"}}…{{else}}…{{end}}"#, label: "If and else"),
            .init(code: "gt .confidence 0.8", label: "Bare condition expression", note: "No braces needed in an IF. Blank is false."),
            .init(code: "and .first_name .company", label: "Both present (and, or, not)")
        ]),
        ("Fallback", [
            .init(code: #"{{.first_name | default "there"}}"#, label: "Use a default when blank")
        ]),
        ("Numbers", [
            .init(code: "gtf .confidence 0.8", label: "Coercing compare (gtf, ltf, gef, lef)", note: "Use when a value might arrive as text."),
            .init(code: "{{add .a .b}}", label: "Math (add, sub, mul, div, mod)")
        ]),
        ("Text and lists", [
            .init(code: "{{title .first_name}}", label: "Title case (also upper, lower, trim)"),
            .init(code: #"contains .contact_email "gmail""#, label: "Substring test, ignores case"),
            .init(code: #"has .ai_labels "Meeting""#, label: "List item test, ignores case"),
            .init(code: #"{{join .ai_labels ", "}}"#, label: "Join a list into text")
        ])
    ]
}

import Foundation

/// Server truth for sending rules (`models.AdvancedOutreachSettings`): bounds, catalogs, checks, summaries and the save review.
enum OutreachRules {
    // MARK: Bounds, mirroring internal/models

    static let questionsMax = 10
    static let questionMaxLength = 300
    static let choiceDescriptionMaxLength = 200
    static let labelMaxLength = 40
    static let choicesMin = 2
    static let choicesMax = 8
    static let questionHold = 1...365
    static let questionHoldDefault = 30
    static let notNowHold = 1...90
    static let notNowHoldDefault = 30
    static let awayHold = 1...90
    static let awayHoldDefault = 7
    static let contentScore = 1...100
    static let contentScoreDefault = 60
    /// The server reads zero or a negative minimum per arm as this.
    static let abSampleDefault = 30
    static let attemptsDefault = 5
    static let windowDefault = 300
    static let copyMaxLength = 300
    static let warmupTagLength = 4...120
    static let warmupTagsMax = 20
    static let defaultHours = [9, 10, 11, 14, 15, 16]

    static let defaultOptOutText = "If this isn't relevant, just reply and let me know and I won't email you again."
    static let defaultLinkIntro = "Not the right person, or not interested?"
    static let defaultLinkText = "Unsubscribe"

    // MARK: Sections

    struct Section: Identifiable, Sendable {
        let id: String
        let title: String
        let symbol: String
        let detail: String
    }

    static let sections: [Section] = [
        .init(id: "send_time_optimization", title: "Sending hours", symbol: "clock",
              detail: "Hold each campaign email until it lands inside the hours you pick, in the recipient's day. It only delays a send, never brings one forward."),
        .init(id: "ab_testing", title: "A/B testing", symbol: "square.split.2x1",
              detail: "How a step's A/B test picks a winner and whether it is applied for you."),
        .init(id: "bounce_pipeline", title: "Bounces and suppression", symbol: "arrow.uturn.backward.circle",
              detail: "What happens after a bounce, complaint or unsubscribe, and when a campaign pauses itself."),
        .init(id: "unsubscribe", title: "Opt-out line", symbol: "hand.raised",
              detail: "The opt-out every campaign email carries after the signature. A campaign can override it in its preferences."),
        .init(id: "reply_intent", title: "Replies", symbol: "arrowshape.turn.up.left",
              detail: "How replies are read, and what a reply, an away message or an unsubscribe request does."),
        .init(id: "inbox_tagging", title: "Inbox tagging", symbol: "tag",
              detail: "What a reply may do once automatic inbox tagging has read it."),
        .init(id: "external_warmup", title: "Warmup from other services", symbol: "eye.slash",
              detail: "Keep warmup mail another service sends through these mailboxes out of the inbox. It stays at your provider, untouched."),
        .init(id: "preflight", title: "Launch checks", symbol: "checklist",
              detail: "What is checked when a campaign launches. Copy scoring is advisory and never blocks a send."),
        .init(id: "task_reliability", title: "Task retries", symbol: "arrow.clockwise",
              detail: "How failed sending tasks are retried and kept."),
        .init(id: "dashboard", title: "Deliverability dashboard", symbol: "chart.bar",
              detail: "Which panels the deliverability dashboard shows."),
    ]

    static func section(_ id: String) -> Section? { sections.first { $0.id == id } }

    /// Field names a person reads, by section and key; anything else falls back to its key.
    static let fieldNames: [String: [String: String]] = [
        "send_time_optimization": ["enabled": "Use the recipient's local hours", "use_contact_timezone": "Read each contact's timezone",
                                   "default_contact_timezone": "Fallback timezone", "preferred_hours": "Delivery hours",
                                   "weekend_weight_multiplier": "Skip weekends"],
        "ab_testing": ["enabled": "A/B testing", "default_winning_rule": "Winner by", "auto_promote_winner": "Promote the winner automatically",
                       "min_sample_size": "Minimum contacts per arm"],
        "bounce_pipeline": ["enabled": "Bounce handling", "auto_suppress_on_bounce": "Suppress invalid addresses",
                            "auto_suppress_on_complaint": "Suppress complaints", "auto_suppress_on_unsubscribe": "Suppress unsubscribes",
                            "auto_pause_campaign_on_spike": "Pause a campaign on a spike", "pause_bounce_rate_threshold": "Pause at bounce rate",
                            "pause_complaint_rate_threshold": "Pause at complaint rate"],
        "unsubscribe": ["mode": "Opt-out line", "text": "Wording", "link_intro": "Wording before the link", "link_text": "Link text"],
        "reply_intent": ["enabled": "Read replies", "positive_keywords": "Positive keywords", "negative_keywords": "Negative keywords",
                         "out_of_office_keywords": "Away keywords", "question_keywords": "Question keywords",
                         "auto_create_crm_task": "Open a task on a reply", "crm_task_intents": "Which replies open a task",
                         "auto_pause_on_negative": "Pause on a negative reply", "auto_suppress_on_unsubscribe_keyword": "Honour replies that ask to stop",
                         "hold_on_out_of_office": "Hold a contact who is away", "out_of_office_hold_days": "Away hold",
                         "stop_all_campaigns_on_reply": "Hold the contact in every other campaign"],
        "inbox_tagging": ["hold_on_not_now": "Hold a contact who says not now", "not_now_hold_days": "Not now hold",
                          "stop_on_declined": "Stop a contact who declines", "task_on_call_request": "Open a task when they ask for a call",
                          "suppress_on_removal_request": "Suppress a contact who asks to be removed",
                          "action_required_in_inbox": "Keep mail that needs action in the inbox",
                          "questions": "Tagging questions", "languages": "Tagging languages"],
        "external_warmup": ["hide_warmbly_marked": "Hide warmup from another Warmbly", "tags": "Warmup tags"],
        "preflight": ["enabled": "Launch checks", "check_tracking_domain": "Tracking domain", "check_unsubscribe_header": "Unsubscribe header",
                      "check_ab_variant_configured": "A/B variants configured", "check_daily_limit": "Daily limit",
                      "check_schedule_window": "Sending window", "check_content_score": "Flag risky copy", "min_content_score": "Minimum copy score"],
        "task_reliability": ["enabled": "Task retries", "dlq_enabled": "Keep tasks that keep failing", "max_attempts": "Attempts per task",
                             "execution_window_seconds": "Execution window"],
        "dashboard": ["enabled": "Dashboard", "show_suppression_log": "Suppression log", "show_intent_summary": "Reply intent summary",
                      "show_dlq_stats": "Failed task counts"],
    ]

    static func fieldName(_ section: String, _ key: String) -> String {
        fieldNames[section]?[key] ?? key.workspaceLabel
    }

    // MARK: Catalogs

    static let winnerRules: [(String, String)] = [("reply_rate", "Reply rate"), ("open_rate", "Open rate"), ("click_rate", "Click rate")]

    /// The task intents a member picks; the two machine intents are one choice, as on the web.
    static let taskIntentChoices: [(id: String, label: String, detail: String)] = [
        ("positive", "Positive", "Interested, wants a call"),
        ("question", "Question", "Asked something"),
        ("neutral", "Neutral", "A human reply that could not be bucketed"),
        ("negative", "Negative", "Not interested"),
        ("out_of_office", "Automated", "Out of office, autoresponders, bounces"),
    ]
    static let automatedIntents = ["out_of_office", "automated"]
    static let defaultTaskIntents = ["positive", "question", "neutral", "negative"]

    /// `models.MailLanguageNames`, sorted by name.
    static let languages: [(code: String, name: String)] = [
        ("ar", "Arabic"), ("bn", "Bengali"), ("bg", "Bulgarian"), ("ca", "Catalan"), ("zh", "Chinese"), ("hr", "Croatian"),
        ("cs", "Czech"), ("da", "Danish"), ("nl", "Dutch"), ("en", "English"), ("et", "Estonian"), ("fil", "Filipino"),
        ("fi", "Finnish"), ("fr", "French"), ("de", "German"), ("el", "Greek"), ("he", "Hebrew"), ("hi", "Hindi"),
        ("hu", "Hungarian"), ("id", "Indonesian"), ("it", "Italian"), ("ja", "Japanese"), ("ko", "Korean"), ("lv", "Latvian"),
        ("lt", "Lithuanian"), ("ms", "Malay"), ("nb", "Norwegian"), ("fa", "Persian"), ("pl", "Polish"), ("pt", "Portuguese"),
        ("ro", "Romanian"), ("ru", "Russian"), ("sr", "Serbian"), ("sk", "Slovak"), ("sl", "Slovenian"), ("es", "Spanish"),
        ("sw", "Swahili"), ("sv", "Swedish"), ("ta", "Tamil"), ("th", "Thai"), ("tr", "Turkish"), ("uk", "Ukrainian"),
        ("ur", "Urdu"), ("vi", "Vietnamese"),
    ]

    /// `replyclassify.LanguagesWithRules`: languages whose quoting, away messages and bounces are read offline.
    static let offlineRuleLanguages: Set<String> = [
        "ar", "bg", "bn", "ca", "cs", "da", "de", "el", "es", "et", "fa", "fi", "fil", "fr", "he", "hi", "hr", "hu", "id", "it",
        "ja", "ko", "lt", "lv", "ms", "nb", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sr", "sv", "sw", "ta", "th", "tr", "uk",
        "ur", "vi", "zh",
    ]

    static func languageName(_ code: String) -> String {
        languages.first { $0.code == code }?.name ?? "Code \(code)"
    }

    static func knownLanguage(_ code: String) -> Bool { languages.contains { $0.code == code } }

    /// `inboxtag.AllLabels`: built-in label names a new question may not take.
    static let reservedLabels: Set<String> = [
        "bounced", "out of office", "auto-reply", "notification", "sales pitch", "interested", "meeting", "pricing", "question",
        "update", "not now", "not interested", "wrong person", "unsubscribe", "legal threat", "action required", "needs review",
        "needs reply", "follow up", "gone quiet",
    ]

    static let actions: [(id: String, label: String)] = [("", "Label only"), ("hold", "Hold the contact"), ("stop", "Stop the contact"), ("task", "Open a task")]

    static func actionDetail(_ type: String, days: Int) -> String {
        switch type {
        case "hold": "Pauses the contact's sequences in every campaign they are in for \(days) \(days == 1 ? "day" : "days"), then they continue. The hold shows on the campaign's Leads tab, where a member can resume it sooner."
        case "stop": "Parks the contact's sequences with no end date. Nothing is unsubscribed and nothing is deleted; a member resumes the lead if the reply was misread."
        case "task": "Opens a CRM task for the mailbox owner, like any other task."
        default: "Files the label on the conversation. Nothing else happens."
        }
    }

    // MARK: Labels and ids

    /// `models.InboxTagLabelName`: letters and digits in any script, single spaces or hyphens between, everything else dropped.
    static func labelName(_ raw: String) -> String {
        var out = String.UnicodeScalarView()
        var pending: Unicode.Scalar?
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            if isLetterOrDigit(scalar) {
                if let mark = pending, !out.isEmpty { out.append(mark) }
                pending = nil
                out.append(scalar)
            } else if scalar == "-" && pending != " " {
                pending = "-"
            } else {
                pending = " "
            }
        }
        return String(out)
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber: true
        default: false
        }
    }

    static func length(_ text: String) -> Int { text.unicodeScalars.count }

    /// `models.ClampLine`'s whitespace collapse, without the clamp: an overlong line is refused here, never cut.
    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// A question id the server keeps: lower-case letters and digits, 1 to 16.
    static func validQuestionID(_ id: String) -> Bool {
        let scalars = id.unicodeScalars
        return (1...16).contains(scalars.count) && scalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
    }

    /// A fresh id in the server's own shape: twelve hex digits.
    static func newQuestionID() -> String {
        String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12))
    }

    /// The label names a question files, as stored.
    static func labels(of question: WorkspaceDocument) -> [String] {
        question.text("type") == "choice"
            ? question.rows("choices").map { $0.text("label") }.filter { !$0.isEmpty }
            : [question.text("label")].filter { !$0.isEmpty }
    }

    /// Labels each saved question already holds, keyed `id/label`, which stay valid even when a built-in label takes the name later.
    static func keptLabels(_ saved: [WorkspaceDocument]) -> Set<String> {
        Set(saved.flatMap { q in labels(of: q).map { q.text("id") + "/" + $0.lowercased() } })
    }

    // MARK: Question checks

    /// What the server would refuse about one question, in words a member can act on.
    static func questionProblems(_ q: WorkspaceDocument, taken: Set<String>, kept: Set<String>) -> [String] {
        var out: [String] = []
        let id = q.text("id")
        let text = oneLine(q.text("question"))
        if text.isEmpty { out.append("Write the question.") }
        if length(text) > questionMaxLength { out.append("The question is \(length(text)) characters; the limit is \(questionMaxLength).") }
        var seen = Set<String>()
        func check(_ raw: String, _ place: String) {
            let name = labelName(raw)
            if name.isEmpty {
                out.append(raw.trimmedField.isEmpty ? "\(place) needs a label." : "\(place)'s label has no letters or digits, so it would file as nothing.")
                return
            }
            let key = name.lowercased()
            if length(name) > labelMaxLength { out.append("\"\(name)\" is \(length(name)) characters; a label can be at most \(labelMaxLength).") }
            if reservedLabels.contains(key) && !kept.contains(id + "/" + key) {
                out.append("\"\(name)\" is a built-in tagging label. Pick another name.")
            } else if taken.contains(key) || seen.contains(key) {
                out.append("\"\(name)\" is already used by another question or option (labels ignore case).")
            }
            seen.insert(key)
        }
        if q.text("type") == "choice" {
            let choices = q.rows("choices")
            if choices.count < choicesMin { out.append("A choice question needs at least \(choicesMin) options; it has \(choices.count).") }
            if choices.count > choicesMax { out.append("A choice question can have at most \(choicesMax) options; it has \(choices.count).") }
            for (i, c) in choices.enumerated() {
                check(c.text("label"), "Option \(i + 1)")
                let description = oneLine(c.text("description"))
                if description.isEmpty { out.append("Option \(i + 1) needs a description, so the classifier knows when it applies.") }
                if length(description) > choiceDescriptionMaxLength {
                    out.append("Option \(i + 1)'s description is \(length(description)) characters; the limit is \(choiceDescriptionMaxLength).")
                }
                out += actionProblems(c.object("action"), "Option \(i + 1)")
            }
        } else if q.text("type") == "yes_no" {
            check(q.text("label"), "The question")
            out += actionProblems(q.object("action"), "The question")
        } else {
            out.append("\"\(q.text("type"))\" isn't a question type this app can edit. Choose yes or no, or a choice.")
        }
        return out
    }

    private static func actionProblems(_ action: WorkspaceDocument, _ place: String) -> [String] {
        let type = action.text("type")
        guard actions.contains(where: { $0.id == type }) else { return ["\(place) has an action this server doesn't accept (\(type))."] }
        guard type == "hold" else { return [] }
        let days = action.int("hold_days", questionHoldDefault)
        return questionHold.contains(days) ? [] : ["\(place) holds for \(days) days; choose between \(questionHold.lowerBound) and \(questionHold.upperBound)."]
    }

    /// The question as the server stores it: labels as filed, single-line text, only the fields its type uses, other keys kept.
    static func finalized(_ q: WorkspaceDocument) -> WorkspaceDocument {
        var out = q
        out["question"] = .string(oneLine(q.text("question")))
        if !q.flag("automated") { out["automated"] = nil }
        if q.text("type") == "choice" {
            out["label"] = nil
            out["action"] = .object(["type": .string("")])
            out["choices"] = .records(q.rows("choices").map { c in
                var choice = c
                choice["label"] = .string(labelName(c.text("label")))
                choice["description"] = .string(oneLine(c.text("description")))
                choice["action"] = .object(normalizedAction(c.object("action")))
                return choice
            })
        } else {
            out["choices"] = nil
            out["label"] = .string(labelName(q.text("label")))
            out["action"] = .object(normalizedAction(q.object("action")))
        }
        return out
    }

    private static func normalizedAction(_ action: WorkspaceDocument) -> WorkspaceDocument {
        var out = action
        if action.text("type") == "hold" { out["hold_days"] = .integer(action.int("hold_days", questionHoldDefault)) } else { out["hold_days"] = nil }
        return out
    }

    // MARK: Whole-settings checks

    struct Issue: Identifiable, Hashable, Sendable {
        let section: String
        let message: String
        var id: String { section + "|" + message }
    }

    static func number(_ doc: WorkspaceDocument, _ key: String) -> Double? {
        if case .number(let n) = doc[key] { return NSDecimalNumber(decimal: n).doubleValue }
        return nil
    }

    static func integer(_ doc: WorkspaceDocument, _ key: String) -> Int? {
        if case .number(let n) = doc[key] { return PreciseInteger.exact(n) }
        return nil
    }

    /// A whole number for a summary: the default when the key is absent, nil when the saved value is not allowed.
    static func summaryCount(_ doc: WorkspaceDocument, _ key: String, fallback: Int, range: ClosedRange<Int>) -> Int? {
        guard doc[key] != nil else { return fallback }
        return integer(doc, key).flatMap { range.contains($0) ? $0 : nil }
    }

    static let invalidSummary = "Not a valid number"

    /// Why a saved minimum per arm is refused, worded for what is actually wrong.
    static func sampleProblem(_ value: WorkspaceValue) -> String? {
        let name = fieldName("ab_testing", "min_sample_size")
        guard case .number(let n) = value else { return "\(name) needs a whole number of at least 1." }
        guard let whole = PreciseInteger.exact(n) else {
            var source = n
            var rounded = Decimal()
            NSDecimalRound(&rounded, &source, 0, .plain)
            if !n.isNaN, rounded == n { return "\(name) is beyond what Warmbly can store. Choose a smaller whole number." }
            return "\(name) needs a whole number of at least 1, not \(n.description)."
        }
        if whole < 0 { return "\(name) can't be negative. Warmbly would read it as \(abSampleDefault)." }
        if whole == 0 { return "\(name) must be at least 1. Zero is read as \(abSampleDefault)." }
        return nil
    }

    /// Everything the server would refuse, clamp or quietly ignore in `settings`; nothing saves while one is open.
    static func issues(_ settings: WorkspaceDocument, campaign: Bool, saved: [WorkspaceDocument]) -> [Issue] {
        var out: [Issue] = []
        func bound(_ section: String, _ key: String, _ range: ClosedRange<Int>, unit: String, required: Bool = true) {
            let doc = settings.object(section)
            guard doc[key] != nil || required else { return }
            guard let value = integer(doc, key) else {
                out.append(.init(section: section, message: "\(fieldName(section, key)) needs a whole number of \(unit) between \(range.lowerBound) and \(range.upperBound)."))
                return
            }
            if !range.contains(value) {
                out.append(.init(section: section, message: "\(fieldName(section, key)) is \(value) \(unit); choose between \(range.lowerBound) and \(range.upperBound)."))
            }
        }

        let send = settings.object("send_time_optimization")
        let hours = send["preferred_hours"]?.items.compactMap { $0.text.isEmpty ? nil : Int($0.text) } ?? []
        if send["preferred_hours"] != nil, hours.isEmpty {
            out.append(.init(section: "send_time_optimization", message: "Pick at least one delivery hour. With none, Warmbly would use 9 to 11am and 2 to 4pm."))
        }
        if hours.contains(where: { !(0...23).contains($0) }) {
            out.append(.init(section: "send_time_optimization", message: "Delivery hours must be between midnight and 11pm."))
        }
        let zone = send.text("default_contact_timezone")
        if !zone.isEmpty, TimeZone(identifier: zone) == nil {
            out.append(.init(section: "send_time_optimization", message: "\"\(zone)\" isn't a timezone Warmbly can read, so sends would aim at UTC. Choose a fallback timezone."))
        }

        let ab = settings.object("ab_testing")
        if let raw = ab["min_sample_size"], let problem = sampleProblem(raw) {
            out.append(.init(section: "ab_testing", message: problem))
        }

        let bounce = settings.object("bounce_pipeline")
        for key in ["pause_bounce_rate_threshold", "pause_complaint_rate_threshold"] where bounce[key] != nil {
            if let value = number(bounce, key), (0...100).contains(value) { continue }
            out.append(.init(section: "bounce_pipeline", message: "\(fieldName("bounce_pipeline", key)) must be a percentage from 0 to 100. Zero turns that check off."))
        }

        let optOut = settings.object("unsubscribe")
        if !["text", "link", "off", ""].contains(optOut.text("mode")) {
            out.append(.init(section: "unsubscribe", message: "Choose how the opt-out line reads. \"\(optOut.text("mode"))\" would be saved as a reply line."))
        }
        for key in ["text", "link_intro", "link_text"] {
            let n = length(oneLine(optOut.text(key)))
            if n > copyMaxLength {
                out.append(.init(section: "unsubscribe", message: "\(fieldName("unsubscribe", key)) is \(n) characters; the limit is \(copyMaxLength)."))
            }
        }

        bound("reply_intent", "out_of_office_hold_days", awayHold, unit: "days", required: false)
        bound("inbox_tagging", "not_now_hold_days", notNowHold, unit: "days", required: false)
        bound("preflight", "min_content_score", contentScore, unit: "points", required: false)
        let tasks = settings.object("task_reliability")
        for key in ["max_attempts", "execution_window_seconds"] where tasks[key] != nil && (integer(tasks, key) ?? 0) < 1 {
            out.append(.init(section: "task_reliability", message: "\(fieldName("task_reliability", key)) needs a whole number of at least 1."))
        }

        let warmup = settings.object("external_warmup")
        let tags = warmup.strings("tags")
        if tags.count > warmupTagsMax {
            out.append(.init(section: "external_warmup", message: "At most \(warmupTagsMax) warmup tags; there are \(tags.count)."))
        }
        var seenTags = Set<String>()
        for tag in tags {
            if let problem = warmupTagProblem(tag) { out.append(.init(section: "external_warmup", message: "\"\(tag)\": \(problem)")) }
            if !seenTags.insert(tag.trimmedField.lowercased()).inserted {
                out.append(.init(section: "external_warmup", message: "\"\(tag)\" is listed twice (tags ignore case)."))
            }
        }

        let intents = settings.object("reply_intent").strings("crm_task_intents")
        let known = Set(taskIntentChoices.map(\.id) + automatedIntents)
        for intent in intents where !known.contains(intent) {
            out.append(.init(section: "reply_intent", message: "\"\(intent)\" isn't a reply intent this server records. Remove it to save."))
        }

        guard !campaign else { return out }
        let questions = settings.object("inbox_tagging").rows("questions")
        if questions.count > questionsMax {
            out.append(.init(section: "inbox_tagging", message: "At most \(questionsMax) tagging questions; there are \(questions.count)."))
        }
        let kept = keptLabels(saved)
        var ids = Set<String>()
        for (i, q) in questions.enumerated() {
            if !validQuestionID(q.text("id")) || !ids.insert(q.text("id")).inserted {
                out.append(.init(section: "inbox_tagging", message: "Question \(i + 1) needs a new identifier. Open it and save it again."))
            }
            let others = Set(questions.enumerated().filter { $0.offset != i }.flatMap { labels(of: $0.element).map { labelName($0).lowercased() } })
            for problem in questionProblems(q, taken: others, kept: kept) {
                out.append(.init(section: "inbox_tagging", message: "Question \(i + 1): \(problem)"))
            }
        }
        return out
    }

    /// Why a warmup tag can't be kept, or nil when it can.
    static func warmupTagProblem(_ tag: String) -> String? {
        let n = length(tag.trimmedField)
        if n < warmupTagLength.lowerBound { return "use at least \(warmupTagLength.lowerBound) characters, so it cannot match ordinary mail." }
        if n > warmupTagLength.upperBound { return "a tag can be at most \(warmupTagLength.upperBound) characters." }
        return nil
    }

    // MARK: Summaries

    static func hour(_ h: Int) -> String {
        if h == 0 { return "12am" }
        if h == 12 { return "12pm" }
        return h < 12 ? "\(h)am" : "\(h - 12)pm"
    }

    /// Collapses hours into "9-11am, 2-4pm", reading each run as the hour slots it starts.
    static func describeHours(_ hours: [Int]) -> String {
        let sorted = Array(Set(hours.filter { (0...23).contains($0) })).sorted()
        guard !sorted.isEmpty else { return "No hours" }
        var runs: [[Int]] = []
        for h in sorted {
            if let last = runs.last?.last, last + 1 == h { runs[runs.count - 1].append(h) } else { runs.append([h]) }
        }
        return runs.map { $0.count == 1 ? hour($0[0]) : "\(hour($0[0]))-\(hour($0[$0.count - 1]))" }.joined(separator: ", ")
    }

    static func hours(_ send: WorkspaceDocument) -> [Int] {
        send["preferred_hours"]?.items.compactMap { Int($0.text) } ?? defaultHours
    }

    static func skipsWeekends(_ send: WorkspaceDocument) -> Bool { (number(send, "weekend_weight_multiplier") ?? 0.5) < 1 }

    static func percent(_ doc: WorkspaceDocument, _ key: String) -> String {
        guard let value = number(doc, key) else { return "not set" }
        return value <= 0 ? "off" : value.formatted(.number.precision(.fractionLength(0...2))) + "%"
    }

    static func taskIntents(_ reply: WorkspaceDocument) -> [String] {
        if case .array = reply["crm_task_intents"] { return reply.strings("crm_task_intents") }
        return defaultTaskIntents
    }

    static func intentNames(_ intents: [String]) -> String {
        var names: [String] = []
        for choice in taskIntentChoices {
            let ids = choice.id == "out_of_office" ? automatedIntents : [choice.id]
            if ids.contains(where: intents.contains) { names.append(choice.label) }
        }
        return names.isEmpty ? "none" : names.joined(separator: ", ")
    }

    static func winnerName(_ rule: String) -> String {
        if let name = winnerRules.first(where: { $0.0 == rule })?.1 { return name }
        return rule.isEmpty ? "Reply rate" : "\(rule.workspaceLabel) (judged by reply rate)"
    }

    static func onOff(_ value: Bool) -> String { value ? "On" : "Off" }

    /// The lines that say what a section does today, read-only.
    static func summary(_ id: String, _ doc: WorkspaceDocument, campaign: Bool) -> [(String, String)] {
        switch id {
        case "send_time_optimization":
            guard doc.flag("enabled") else { return [("Local hours", "Off: sends follow each campaign's own schedule")] }
            return [("Delivery hours", describeHours(hours(doc))),
                    ("Timezone", doc.flag("use_contact_timezone", true) ? "Each contact's, else \(doc.text("default_contact_timezone", "UTC"))" : doc.text("default_contact_timezone", "UTC")),
                    ("Weekends", skipsWeekends(doc) ? "Skipped" : "Allowed")]
        case "ab_testing":
            return [("A/B testing", onOff(doc.flag("enabled"))), ("Winner by", winnerName(doc.text("default_winning_rule"))),
                    ("Minimum per arm", summaryCount(doc, "min_sample_size", fallback: abSampleDefault, range: 1...Int.max).map { "\($0) contacts" } ?? invalidSummary),
                    ("Promote winner", doc.flag("auto_promote_winner") ? "Automatically" : "By hand")]
        case "bounce_pipeline":
            let suppressed = [("auto_suppress_on_bounce", "invalid addresses"), ("auto_suppress_on_complaint", "complaints"),
                              ("auto_suppress_on_unsubscribe", "unsubscribes")].filter { doc.flag($0.0) }.map(\.1)
            return [("Suppresses", suppressed.isEmpty ? "Nothing automatically" : suppressed.joined(separator: ", ")),
                    ("Pauses a campaign", doc.flag("auto_pause_campaign_on_spike")
                        ? "At \(percent(doc, "pause_bounce_rate_threshold")) bounces or \(percent(doc, "pause_complaint_rate_threshold")) complaints" : "Never")]
        case "unsubscribe":
            switch doc.text("mode", "text") {
            case "link": return [("Opt-out line", "Unsubscribe link"), ("Reads", "\(doc.text("link_intro", defaultLinkIntro)) \(doc.text("link_text", defaultLinkText))")]
            case "off": return [("Opt-out line", "Nothing in the body")]
            default: return [("Opt-out line", "Reply to opt out"), ("Reads", doc.text("text", defaultOptOutText))]
            }
        case "reply_intent":
            guard doc.flag("enabled") else { return [("Reply reading", "Off")] }
            return [("Away messages", doc.flag("hold_on_out_of_office")
                        ? summaryCount(doc, "out_of_office_hold_days", fallback: awayHoldDefault, range: awayHold).map { "Hold up to \($0) days" } ?? invalidSummary
                        : "Not held"),
                    ("Tasks", doc.flag("auto_create_crm_task") ? intentNames(taskIntents(doc)) : "Off"),
                    ("Stop requests", doc.flag("auto_suppress_on_unsubscribe_keyword") ? "Suppressed" : "Not acted on"),
                    ("Other campaigns", doc.flag("stop_all_campaigns_on_reply") ? "Held for a year on a reply" : "Keep running")]
        case "inbox_tagging":
            var lines: [(String, String)] = [
                ("Not now", doc.flag("hold_on_not_now")
                    ? summaryCount(doc, "not_now_hold_days", fallback: notNowHoldDefault, range: notNowHold).map { "Hold \($0) days" } ?? invalidSummary
                    : "Label only"),
                ("Declines", doc.flag("stop_on_declined") ? "Stop the contact" : "Label only"),
                ("Call requests", doc.flag("task_on_call_request") ? "Open a task" : "Label only"),
                ("Removal requests", doc.flag("suppress_on_removal_request") ? "Suppress" : "Label only"),
                ("Mail that needs action", doc.flag("action_required_in_inbox") ? "Kept in the inbox" : "Filed as automated"),
            ]
            if !campaign {
                let codes = doc.strings("languages")
                lines.append(("Languages", codes.isEmpty ? "Default set" : codes.map(languageName).joined(separator: ", ")))
                lines.append(("Your questions", "\(doc.rows("questions").count) of \(questionsMax)"))
            }
            return lines
        case "external_warmup":
            let tags = doc.strings("tags")
            return [("Other Warmbly warmup", doc.flag("hide_warmbly_marked") ? "Hidden" : "Shown"),
                    ("Warmup tags", tags.isEmpty ? "None" : "\(tags.count) hidden")]
        case "preflight":
            guard doc.flag("enabled") else { return [("Launch checks", "Off")] }
            let checks = ["check_tracking_domain", "check_unsubscribe_header", "check_ab_variant_configured", "check_daily_limit", "check_schedule_window"]
                .filter { doc.flag($0) }.count
            return [("Checks on", "\(checks) of 5"),
                    ("Risky copy", doc.flag("check_content_score")
                        ? summaryCount(doc, "min_content_score", fallback: contentScoreDefault, range: contentScore).map { "Flagged below \($0)" } ?? invalidSummary
                        : "Not scored")]
        case "task_reliability":
            return [("Attempts", summaryCount(doc, "max_attempts", fallback: attemptsDefault, range: 1...Int.max).map { "\($0)" } ?? invalidSummary),
                    ("Window", summaryCount(doc, "execution_window_seconds", fallback: windowDefault, range: 1...Int.max).map { "\($0) seconds" } ?? invalidSummary),
                    ("Keep failures", onOff(doc.flag("dlq_enabled")))]
        default:
            let panels = ["show_suppression_log", "show_intent_summary", "show_dlq_stats"].filter { doc.flag($0) }.count
            return [("Dashboard", onOff(doc.flag("enabled"))), ("Panels", "\(panels) of 3")]
        }
    }

    // MARK: Review

    struct Change: Identifiable, Sendable {
        let id: String
        let line: String
        let warning: String?
    }

    static func render(_ section: String, _ key: String, _ value: WorkspaceValue?) -> String {
        guard let value else { return "default" }
        switch (section, key) {
        case ("send_time_optimization", "preferred_hours"): return describeHours(value.items.compactMap { Int($0.text) })
        case ("send_time_optimization", "weekend_weight_multiplier"): return skipsWeekends(["weekend_weight_multiplier": value]) ? "on" : "off"
        case ("ab_testing", "default_winning_rule"): return winnerName(value.text)
        case ("reply_intent", "crm_task_intents"): return intentNames(value.strings)
        case ("inbox_tagging", "languages"): return value.strings.isEmpty ? "default set" : value.strings.map(languageName).joined(separator: ", ")
        case ("inbox_tagging", "questions"): return "\(value.records.count) \(value.records.count == 1 ? "question" : "questions")"
        case ("unsubscribe", "mode"): return ["text": "reply to opt out", "link": "unsubscribe link", "off": "nothing"][value.text] ?? value.text
        case ("bounce_pipeline", "pause_bounce_rate_threshold"), ("bounce_pipeline", "pause_complaint_rate_threshold"):
            return percent(["v": value], "v")
        default: break
        }
        switch value {
        case .bool(let on): return on ? "on" : "off"
        case .array(let items): return items.isEmpty ? "none" : items.map(\.text).joined(separator: ", ")
        case .string(let text): return text.isEmpty ? "default wording" : "\"\(text)\""
        case .null: return "default"
        default: return value.text
        }
    }

    /// Every field that differs from what was opened, with a warning where the change reaches far or cannot be undone.
    static func changes(from original: WorkspaceDocument, to draft: WorkspaceDocument) -> [Change] {
        var out: [Change] = []
        let order = sections.map(\.id) + Set(original.keys).union(draft.keys).subtracting(sections.map(\.id)).sorted()
        for section in order {
            let before = original[section], after = draft[section]
            guard before != after else { continue }
            guard case .object(let next)? = after else {
                out.append(.init(id: section, line: "\(section.workspaceLabel) changes", warning: nil))
                continue
            }
            let old = before?.record ?? [:]
            let title = self.section(section)?.title ?? section.workspaceLabel
            for key in Set(old.keys).union(next.keys).sorted() where old[key] != next[key] {
                if key == "questions" {
                    out += questionChanges(old.rows(key), next.rows(key))
                    continue
                }
                out.append(.init(id: section + "." + key, line: "\(title): \(fieldName(section, key)) → \(render(section, key, next[key]))",
                                 warning: warning(section, key, old: old[key], new: next[key])))
            }
        }
        return out
    }

    private static func questionChanges(_ old: [WorkspaceDocument], _ new: [WorkspaceDocument]) -> [Change] {
        var out: [Change] = []
        let oldIDs = Set(old.map { $0.text("id") }), newIDs = Set(new.map { $0.text("id") })
        for q in new where !oldIDs.contains(q.text("id")) {
            out.append(.init(id: "q+" + q.text("id"), line: "Tagging question added: \(q.text("question"))", warning: nil))
        }
        for q in old where !newIDs.contains(q.text("id")) {
            out.append(.init(id: "q-" + q.text("id"), line: "Tagging question removed: \(q.text("question"))",
                             warning: "New replies stop being asked it and its labels are no longer filed."))
        }
        for q in new where oldIDs.contains(q.text("id")) && old.first(where: { $0.text("id") == q.text("id") }) != q {
            out.append(.init(id: "q~" + q.text("id"), line: "Tagging question edited: \(q.text("question"))", warning: nil))
        }
        if out.isEmpty, old != new { out.append(.init(id: "q.order", line: "Tagging questions reordered", warning: nil)) }
        return out
    }

    private static func warning(_ section: String, _ key: String, old: WorkspaceValue?, new: WorkspaceValue?) -> String? {
        let on = new == .bool(true)
        switch (section, key) {
        case ("inbox_tagging", "suppress_on_removal_request") where on:
            return "Suppression is permanent until a member removes the entry."
        case ("reply_intent", "stop_all_campaigns_on_reply") where on:
            return "A reply holds the contact in every other campaign for a year."
        case ("reply_intent", "auto_pause_on_negative") where on:
            return "A negative reply pauses the campaign it answered."
        case ("unsubscribe", "mode") where new?.text == "off":
            return "Emails carry no opt-out in the body; keep each campaign's unsubscribe header on."
        case ("send_time_optimization", "enabled") where on:
            return "Sends wait for the chosen hours, which can delay campaign mail."
        case ("bounce_pipeline", _) where new == .bool(false) && key.hasPrefix("auto_suppress"):
            return "Addresses that should not be emailed again stay sendable."
        case ("external_warmup", "tags"):
            return "Mail containing a tag is hidden from the inbox, including mail already there."
        default:
            return nil
        }
    }

    // MARK: Rebase

    /// Applies only what the member changed onto the latest saved settings; fields both sides changed differently come back as conflicts.
    static func rebase(original: WorkspaceDocument, draft: WorkspaceDocument, latest: WorkspaceDocument,
                       preferMine: Bool = false) -> (WorkspaceDocument, [String]) {
        var merged = latest
        var conflicts: [String] = []
        for key in Set(original.keys).union(draft.keys) where original[key] != draft[key] {
            let mine = draft[key], base = original[key], theirs = latest[key]
            if theirs == base || theirs == mine {
                merged[key] = mine
                continue
            }
            guard case .object(let mineDoc)? = mine, case .object(let theirDoc)? = theirs else {
                conflicts.append(key.workspaceLabel)
                if preferMine { merged[key] = mine }
                continue
            }
            let baseDoc = base?.record ?? [:]
            var section = theirDoc
            for field in Set(baseDoc.keys).union(mineDoc.keys) where baseDoc[field] != mineDoc[field] {
                if theirDoc[field] == baseDoc[field] || theirDoc[field] == mineDoc[field] {
                    section[field] = mineDoc[field]
                } else {
                    conflicts.append("\(self.section(key)?.title ?? key.workspaceLabel): \(fieldName(key, field))")
                    if preferMine { section[field] = mineDoc[field] }
                }
            }
            merged[key] = .object(section)
        }
        return (merged, conflicts.sorted())
    }
}

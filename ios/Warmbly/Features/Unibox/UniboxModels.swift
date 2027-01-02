import SwiftUI

// MARK: - Scopes

/// What the list shows. Each case maps to `GET /v1/unibox` params, and its
/// `key` is the rail's scope key, shared with the web (`folder:inbox`).
enum UniboxScope: Hashable {
    case all, unread, today, week, awaiting, agentDrafts, snoozed, scheduled, uncategorized
    case folder(String)
    case mailbox(id: String, label: String)
    case tag(id: String, label: String)
    case category(id: String, label: String, colorHex: String?)
    case view(String)
    /// Inbox mail answering any of these campaigns; build it with `campaigns(_:)`, which keeps the ids in one order.
    case campaignSet([String])
    /// Inbox mail that belongs to no campaign.
    case outsideCampaigns

    static func campaigns(_ ids: [String]) -> UniboxScope {
        .campaignSet(Array(Set(ids.map { $0.lowercased() })).sorted())
    }

    static let inbox = UniboxScope.folder("inbox")

    var key: String {
        switch self {
        case .all: "all"
        case .unread: "unread"
        case .today: "today"
        case .week: "week"
        case .awaiting: "awaiting"
        case .agentDrafts: "agent_drafts"
        case .snoozed: "snoozed"
        case .scheduled: "scheduled"
        case .uncategorized: "uncategorized"
        case let .folder(folder): "folder:\(folder)"
        case let .mailbox(id, _): "mailbox:\(id)"
        case let .tag(id, _): "tag:\(id)"
        case let .category(id, _, _): "category:\(id)"
        case let .view(id): "view:\(id)"
        case let .campaignSet(ids): "campaign:\(ids.joined(separator: ","))"
        case .outsideCampaigns: "no_campaign"
        }
    }

    var title: String {
        switch self {
        case .all: return "All mail"
        case .unread: return "Unread"
        case .today: return "Today"
        case .week: return "Last 7 days"
        case .awaiting: return "Awaiting reply"
        case .agentDrafts: return "Agent drafts"
        case .snoozed: return "Snoozed"
        case .scheduled: return "Scheduled"
        case .uncategorized: return "Uncategorized"
        case let .folder(folder): return UniboxRail.folderTitle(folder)
        case let .mailbox(_, label): return label
        case let .tag(_, label): return label
        case let .category(_, label, _): return label
        case let .view(id): return UniboxRail.views.first { $0.id == id }?.label ?? "View"
        case let .campaignSet(ids): return ids.count == 1 ? "Campaign" : "\(ids.count) campaigns"
        case .outsideCampaigns: return "Outside campaigns"
        }
    }
}

// MARK: - Search operators

/// Gmail-style operators parsed out of the search field:
/// `from:` `with:` `subject:` `label:` `mailbox:` `after:` `before:` `sort:oldest`
/// `is:unread|read|snoozed|awaiting|uncategorized`. Values may be quoted
/// (`from:"alice smith"`); anything else is free text, which the server matches
/// against the subject, preview, body and the people on each message.
struct UniboxParsedQuery {
    var text = ""
    var from: String?
    /// Someone on the conversation in either direction (`address`).
    var address: String?
    var subject: String?
    var unread = false
    var read = false
    var oldestFirst = false
    var snoozed = false
    var awaiting = false
    var uncategorized = false
    var labelNames: [String] = []
    var mailboxTerms: [String] = []
    var after: String?
    var before: String?

    var hasOperators: Bool {
        from != nil || address != nil || subject != nil || unread || read || oldestFirst || snoozed || awaiting || uncategorized
            || !labelNames.isEmpty || !mailboxTerms.isEmpty || after != nil || before != nil
    }

    var isEmpty: Bool { text.isEmpty && !hasOperators }
}

enum UniboxQueryParser {
    static func parse(_ raw: String) -> UniboxParsedQuery {
        var parsed = UniboxParsedQuery()
        var freeText: [String] = []

        for token in tokenize(raw) {
            guard let colon = token.firstIndex(of: ":"), colon != token.startIndex else {
                freeText.append(token)
                continue
            }
            let key = token[..<colon].lowercased()
            let value = String(token[token.index(after: colon)...])
            switch key {
            case "from", "sender":
                if !value.isEmpty { parsed.from = value }
            case "with", "address", "participant":
                if !value.isEmpty { parsed.address = value }
            case "sort", "order":
                if value.lowercased() == "oldest" { parsed.oldestFirst = true } else { freeText.append(token) }
            case "subject":
                if !value.isEmpty { parsed.subject = value }
            case "label", "in", "category":
                if !value.isEmpty { parsed.labelNames.append(value.lowercased()) }
            case "mailbox", "to", "account":
                if !value.isEmpty { parsed.mailboxTerms.append(value.lowercased()) }
            case "after", "since":
                if !value.isEmpty { parsed.after = value }
            case "before", "until":
                if !value.isEmpty { parsed.before = value }
            case "is":
                switch value.lowercased() {
                case "unread", "unseen": parsed.unread = true
                case "read", "seen": parsed.read = true
                case "snoozed": parsed.snoozed = true
                case "awaiting": parsed.awaiting = true
                case "uncategorized", "unlabeled", "unlabelled": parsed.uncategorized = true
                default: freeText.append(token)
                }
            case "no", "has":
                if value.lowercased() == "label" || value.lowercased() == "labels" {
                    parsed.uncategorized = (key == "no")
                } else {
                    freeText.append(token)
                }
            default:
                freeText.append(token)
            }
        }
        parsed.text = freeText.joined(separator: " ")
        return parsed
    }

    /// Whitespace split that keeps quoted spans together and strips quotes.
    private static func tokenize(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for character in raw {
            if character == "\"" {
                inQuotes.toggle()
                continue
            }
            if character.isWhitespace, !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }
}

// MARK: - Overview

struct UniboxMailboxCount: Codable, Identifiable, Sendable, Hashable {
    var id: String
    var email: String?
    var name: String?
    var unread: Int?
    var total: Int?

    enum CodingKeys: String, CodingKey {
        case id, email, name, unread, total
    }
}

struct UniboxGroupCount: Codable, Identifiable, Sendable, Hashable {
    var id: String
    var title: String?
    var color: String?
    var unread: Int?
    var total: Int?

    enum CodingKeys: String, CodingKey {
        case id, title, color, unread, total
    }
}

/// One canonical folder's counts; the server always sends all six.
struct UniboxFolderCount: Codable, Sendable, Hashable {
    var folder: String
    var unread: Int?
    var total: Int?
}

struct UniboxOverview: Codable, Sendable {
    var total: Int?
    var unread: Int?
    var today: Int?
    var week: Int?
    var snoozed: Int?
    var awaitingReply: Int?
    var automated: Int?
    var automatedUnread: Int?
    var awaitingAgentDraft: Int?
    var scheduledPending: Int?
    var scheduledPendingMax: Int?
    var folders: [UniboxFolderCount]?
    var mailboxes: [UniboxMailboxCount]?
    var tags: [UniboxGroupCount]?
    var categories: [UniboxGroupCount]?
    var generatedAt: Date?
    /// Social conversations with unread messages; absent without the add-on or when it could not be counted.
    var socialUnread: Int?

    enum CodingKeys: String, CodingKey {
        case total, unread, today, week, snoozed, automated, folders, mailboxes, tags, categories
        case socialUnread = "social_unread"
        case automatedUnread = "automated_unread"
        case awaitingAgentDraft = "awaiting_agent_draft"
        case awaitingReply = "awaiting_reply"
        case scheduledPending = "scheduled_pending"
        case scheduledPendingMax = "scheduled_pending_max"
        case generatedAt = "generated_at"
    }
}

// MARK: - Conversation labels

struct UniboxLabel: Codable, Identifiable, Sendable, Hashable {
    var id: String
    var title: String?
    var color: String?

    enum CodingKeys: String, CodingKey {
        case id, title, color
    }
}

// MARK: - Message preview (list + thread rows)

/// `models.EmailMessageStoreDataPreview` — one row per thread in the list,
/// one row per message on the thread endpoint. Bodies are NOT included.
struct UniboxMessage: Codable, Identifiable, Sendable, Hashable {
    var id: String
    var emailID: String?
    var threadID: String?
    var fromAddr: [String]?
    var toAddr: [String]?
    var subject: String?
    var snippet: String?
    var internalDate: Date?
    var seen: Bool?
    var messageCount: Int?
    var hasUnread: Bool?
    var labels: [UniboxLabel]?
    /// Thread reads only: the mailbox whose mail this answers, when a shared reply inbox holds it; omitted outside the caller's grants.
    var answersMailboxID: String? = nil
    /// List reads only: the campaign this conversation answers; omitted outside the caller's grants.
    var campaignID: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, subject, snippet, seen, labels
        case emailID = "email_id"
        case threadID = "thread_id"
        case fromAddr = "from_addr"
        case toAddr = "to_addr"
        case internalDate = "internal_date"
        case messageCount = "message_count"
        case hasUnread = "has_unread"
        case answersMailboxID = "answers_mailbox_id"
        case campaignID = "campaign_id"
    }
}

extension UniboxMessage {
    /// Thread identity: `thread_id`, falling back to the message id for
    /// unthreaded singletons — mirrors `row.thread_id || row.id` on the web.
    var threadKey: String {
        if let threadID, !threadID.isEmpty { return threadID }
        return id
    }

    var sender: String { fromAddr?.first ?? "" }
    var senderDisplay: String { sender.isEmpty ? "Unknown sender" : UniboxAddress.display(sender) }
    var senderBare: String { UniboxAddress.bare(sender) }
    var recipientBare: String { toAddr?.first.map(UniboxAddress.bare) ?? "" }
    var isUnread: Bool { hasUnread ?? (seen == false) }
}

// MARK: - Full message (HTML body)

/// `models.EmailMessage` from `GET /v1/unibox/:id`. Note the literal
/// `"ReplyTo"` json tag (capital R, no underscore) — everything else is snake_case.
struct UniboxMessageDetail: Codable, Sendable {
    var id: String
    /// The connected mailbox holding the message.
    var emailID: String? = nil
    /// Canonical folder (`inbox`, `sent`, `drafts`, `archive`, `spam`, `trash`).
    var folder: String? = nil
    var threadID: String?
    var flags: [String]?
    var bcc: [String]?
    var cc: [String]?
    var date: Date?
    var from: [String]?
    var inReplyTo: [String]?
    var messageID: String?
    var replyTo: [String]?
    var to: [String]?
    var subject: String?
    var internalDate: Date?
    var bodyPlain: String?
    var bodyHTML: String?
    /// Only a preview of the body is stored; a forward then carries that preview.
    var bodyTruncated: Bool?

    enum CodingKeys: String, CodingKey {
        case id, flags, bcc, cc, date, from, to, subject
        case emailID = "email_id"
        case folder
        case bodyTruncated = "body_truncated"
        case threadID = "thread_id"
        case inReplyTo = "in_reply_to"
        case messageID = "message_id"
        case replyTo = "ReplyTo"
        case internalDate = "internal_date"
        case bodyPlain = "body_plain"
        case bodyHTML = "body_html"
    }
}

// MARK: - Snooze

struct UniboxSnooze: Codable, Identifiable, Sendable {
    var id: String
    var userID: String?
    var threadID: String?
    var snoozedUntil: Date?
    var createdAt: Date?
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case userID = "user_id"
        case threadID = "thread_id"
        case snoozedUntil = "snoozed_until"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

struct UniboxSnoozeRequest: Encodable, Sendable {
    var threadID: String
    var snoozedUntil: Date

    enum CodingKeys: String, CodingKey {
        case threadID = "thread_id"
        case snoozedUntil = "snoozed_until"
    }
}

// MARK: - Scheduled sends

/// `models.UniboxScheduledItem`.
struct ScheduledSend: Codable, Identifiable, Sendable, Hashable {
    var taskID: String
    var scheduledAt: Date?
    var createdAt: Date?
    var accountID: String?
    var accountEmail: String?
    var accountName: String?
    var to: [String]?
    var cc: [String]?
    var bcc: [String]?
    var subject: String?
    var snippet: String?
    var threadID: String?

    var id: String { taskID }

    enum CodingKeys: String, CodingKey {
        case to, cc, bcc, subject, snippet
        case taskID = "task_id"
        case scheduledAt = "scheduled_at"
        case createdAt = "created_at"
        case accountID = "account_id"
        case accountEmail = "account_email"
        case accountName = "account_name"
        case threadID = "thread_id"
    }
}

// MARK: - Seen / reply payloads

/// `models.MarkSeen` — the body IS the echo response shape.
struct UniboxMarkSeenRequest: Codable, Sendable {
    var emailIDs: [String]
    var seen: Bool
    /// Marks a whole folder instead of the listed messages.
    var folder: String?

    enum CodingKeys: String, CodingKey {
        case seen, folder
        case emailIDs = "email_ids"
    }
}

struct UniboxReplyRequest: Encodable, Sendable {
    var emailAccountID: String
    var to: [String]
    var cc: [String]?
    var bcc: [String]?
    var subject: String
    var bodyHTML: String?
    var bodyPlain: String?
    var inReplyTo: [String]?
    var threadID: String?
    var sendMode: String?
    var scheduledAt: Date?
    /// Makes the send a forward of that stored message; the server attaches it under the note.
    var forwardMessageID: String? = nil
    /// The stored message the server quotes under the reply.
    var quoteMessageID: String? = nil
    /// Earlier messages quoted below it, in the order they were previewed.
    var quoteHistoryIDs: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case to, cc, bcc, subject
        case emailAccountID = "email_account_id"
        case bodyHTML = "body_html"
        case bodyPlain = "body_plain"
        case inReplyTo = "in_reply_to"
        case forwardMessageID = "forward_message_id"
        case quoteMessageID = "quote_message_id"
        case quoteHistoryIDs = "quote_history_ids"
        case threadID = "thread_id"
        case sendMode = "send_mode"
        case scheduledAt = "scheduled_at"
    }
}

/// `emailsend.SendEmailResponse`.
struct UniboxSendResponse: Codable, Sendable {
    var taskID: String?
    var scheduledAt: Date?
    var sendMode: String?

    enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
        case scheduledAt = "scheduled_at"
        case sendMode = "send_mode"
    }
}

// MARK: - Navigation + compose context

/// Value passed into the thread screen.
struct UniboxThread: Hashable {
    var key: String
    var mailboxID: String?
    var mailboxEmail: String?
    var subject: String?
}

struct UniboxComposeContext {
    var accountID: String
    var accountEmail: String?
    var to: [String]
    var cc: [String]
    var subject: String
    var threadID: String?
    var inReplyTo: [String]
    /// The stored message a forward attaches; a forward carries no thread or In-Reply-To.
    var forward: UniboxForwardSource? = nil
    /// The stored message (`unibox_emails.id`) this reply answers or this forward carries.
    var sourceMessageID: String? = nil
    /// What the composer shows of that message, so the member sees what they answer.
    var source: UniboxReplySource? = nil
    /// The mailbox holding that message; `accountID` is the default sender, which differs for a shared reply inbox.
    var holderMailboxID: String? = nil
    /// Why `accountID` is the default sender.
    var senderReason: UniboxSenderReason = .holder
    /// The sender chosen in an earlier session of this reply (an undone send); nil keeps the default.
    var chosenSenderID: String? = nil
    /// The sender cannot change: the inbox agent's reviewed mailbox.
    var senderLocked: Bool = false
    /// Why this reply cannot go out yet; Send stays off while it is set.
    var problem: String? = nil
    /// Said above the fields: a sent copy, a missing recipient, a Reply-To that names someone else.
    var notes: [String] = []
    /// The message's own Reply-To, offered as a one-tap recipient when it differs from `to`.
    var replyToAddress: String? = nil
    /// The answered message as loaded for this reply, previewed as its quote.
    var answered: UniboxMessageDetail? = nil

    /// The mailbox a reply goes out from when nobody picks another.
    var defaultSenderID: String { accountID }
}

/// Why a reply's default sender is the mailbox it is.
enum UniboxSenderReason: Equatable, Sendable {
    /// The mailbox holding the message.
    case holder
    /// The active mailbox that emailed them and pointed its Reply-To at the shared inbox holding the reply.
    case answersFromSender
    /// The inbox agent's reviewed mailbox.
    case agentDraft
}

/// Whether a stored message came in or is the workspace's own sent copy.
enum UniboxMessageDirection: Equatable, Sendable {
    case received
    case sentCopy
}

/// The message a reply answers, as the composer names it.
struct UniboxReplySource: Equatable, Sendable {
    var messageID: String
    var from: String
    var subject: String
    var date: Date?
    var direction: UniboxMessageDirection
    /// It is the newest message loaded in the conversation.
    var isNewest: Bool
}

/// The message a forward carries, with what the composer previews of it.
struct UniboxForwardSource: Hashable, Sendable {
    var messageID: String
    var from: String
    var subject: String
}

enum UniboxSendMode: String, CaseIterable, Identifiable {
    case instant, smart, scheduled

    var id: String { rawValue }

    var label: String {
        switch self {
        case .instant: return "Now"
        case .smart: return "Smart"
        case .scheduled: return "Later"
        }
    }
}

// MARK: - Snooze presets

enum UniboxSnoozePreset: CaseIterable {
    case laterToday, tomorrowMorning, nextWeek

    var label: String {
        switch self {
        case .laterToday: return "In 3 hours"
        case .tomorrowMorning: return "Tomorrow 9 AM"
        case .nextWeek: return "Monday 9 AM"
        }
    }

    var date: Date {
        let calendar = Calendar.current
        switch self {
        case .laterToday:
            return Date().addingTimeInterval(3 * 3600)
        case .tomorrowMorning:
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: .now)) ?? .now
            return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)
                ?? Date().addingTimeInterval(24 * 3600)
        case .nextWeek:
            let components = DateComponents(hour: 9, minute: 0, weekday: 2)
            return calendar.nextDate(after: .now, matching: components, matchingPolicy: .nextTime)
                ?? Date().addingTimeInterval(7 * 24 * 3600)
        }
    }
}

// MARK: - Address + formatting helpers

enum UniboxAddress {
    /// Extracts the bare address from `"Display Name <addr>"` forms.
    static func bare(_ raw: String) -> String {
        if let start = raw.firstIndex(of: "<"), let end = raw.firstIndex(of: ">"), start < end {
            return String(raw[raw.index(after: start) ..< end]).trimmingCharacters(in: .whitespaces)
        }
        return raw.trimmingCharacters(in: .whitespaces)
    }

    static func display(_ raw: String) -> String {
        if let start = raw.firstIndex(of: "<") {
            let name = String(raw[..<start]).trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
            if !name.isEmpty { return name }
        }
        return bare(raw)
    }
}

enum UniboxFormat {
    private static let timeOnly: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        return formatter
    }()

    private static let weekday: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE"
        return formatter
    }()

    private static let shortDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter
    }()

    private static let absolute: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let dayParamFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    /// Compact inbox timestamp: time today, weekday this week, else "Jul 1".
    static func listTime(_ date: Date?) -> String {
        guard let date else { return "" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return timeOnly.string(from: date) }
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: date),
            to: calendar.startOfDay(for: .now)
        ).day ?? 99
        if days >= 0, days < 7 { return weekday.string(from: date) }
        return shortDate.string(from: date)
    }

    static func absoluteTime(_ date: Date?) -> String {
        guard let date else { return "" }
        return absolute.string(from: date)
    }

    /// `since`/`until` param: local `yyyy-MM-dd`.
    static func dayParam(daysBack: Int) -> String {
        let calendar = Calendar.current
        let day = calendar.date(byAdding: .day, value: -daysBack, to: calendar.startOfDay(for: .now)) ?? .now
        return dayParamFormatter.string(from: day)
    }

    /// The start of a local day as an RFC 3339 instant, so "today" means the member's day, as on the web.
    static func dayStart(daysBack: Int) -> String {
        let calendar = Calendar.current
        let day = calendar.date(byAdding: .day, value: -daysBack, to: calendar.startOfDay(for: .now)) ?? .now
        return day.formatted(.iso8601)
    }

    /// A typed `yyyy-MM-dd` as the start of that local day (`after:`), or of the day after (`before:`, inclusive).
    static func dayBoundary(_ raw: String, endOfDay: Bool) -> String? {
        guard raw.count == 10, let day = dayParamFormatter.date(from: raw) else { return nil }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: day)
        let bound = endOfDay ? (calendar.date(byAdding: .day, value: 1, to: start) ?? start) : start
        return bound.formatted(.iso8601)
    }
}

extension Color {
    /// Parses server label colors like "#22c55e".
    init?(uniboxHex raw: String?) {
        guard let raw else { return nil }
        var cleaned = raw.trimmingCharacters(in: .whitespaces)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else { return nil }
        self.init(hex: value)
    }
}

// MARK: - AI writing assistant

/// Shared result of `POST /v1/generation/write`, `/v1/generation/edit`, and
/// `/v1/unibox/reply/draft`; 402 means the workspace balance is too low.
struct AIWriteResponse: Codable, Sendable {
    var text: String
    var creditsRemaining: Int?
    var creditsCharged: Int?
    /// What the call cost the balance; nil from a backend before the balance.
    var chargedUSD: Double?
    var tokensUsed: Int?
    var model: String?

    enum CodingKeys: String, CodingKey {
        case text, model
        case creditsRemaining = "credits_remaining"
        case creditsCharged = "credits_charged"
        case chargedUSD = "charged_usd"
        case tokensUsed = "tokens_used"
    }

    /// "$0.013 · 1.4k tok"; nil when nothing was charged (local model).
    var usage: String? {
        let charge: String
        if let chargedUSD {
            guard chargedUSD > 0 else { return nil }
            charge = WFormat.usd(chargedUSD, precise: true)
        } else {
            guard let creditsCharged, creditsCharged > 0 else { return nil }
            charge = "\(creditsCharged) credit\(creditsCharged == 1 ? "" : "s")"
        }
        guard let tokensUsed, tokensUsed > 0 else { return charge }
        return "\(charge) · \(WFormat.compact(tokensUsed)) tok"
    }
}

/// `POST /v1/unibox/reply/draft`: thread-grounded reply draft. The server
/// assembles thread history + contact context + voice profile.
struct AIDraftReplyRequest: Encodable, Sendable {
    var threadID: String
    var instruction: String?

    enum CodingKeys: String, CodingKey {
        case instruction
        case threadID = "thread_id"
    }
}

/// `POST /v1/generation/edit`: rewrite a passage with the instruction; the
/// passage and context are fenced server-side as untrusted content.
struct AIEditRequest: Encodable, Sendable {
    var text: String
    var instruction: String
    var context: String?
    var tone: String?
}

/// Tone presets mirrored from the web "Write with AI" popover.
enum AIWriteTone: String, CaseIterable, Identifiable {
    case standard = ""
    case friendly, professional, casual, concise, persuasive

    var id: String { rawValue }

    var label: String {
        self == .standard ? "Default" : rawValue.capitalized
    }
}

// MARK: - Thread label editing

/// `PUT /v1/unibox/thread/labels` body: replaces the full label set.
struct UniboxSetLabelsRequest: Encodable, Sendable {
    var threadID: String
    var categoryIDs: [String]

    enum CodingKeys: String, CodingKey {
        case threadID = "thread_id"
        case categoryIDs = "category_ids"
    }
}

/// `GET /v1/contacts/lookup` wraps the match in a `contact` key.
struct ContactLookupEnvelope: Codable, Sendable {
    var contact: Contact?
    /// `email` when the address is the contact's, `thread` when the conversation answers a campaign send to them.
    var match: String?
}

// MARK: - Action scope

/// The sign-in, server and workspace an inbox action was chosen in; requests reach only it and answers apply only while it's on screen.
struct UniboxActionScope: Equatable, Sendable {
    let owner: WorkspaceOwner
    let identity: Int
    let origin: String

    /// The scope on screen now; nil while no workspace is open or it changed during the read.
    @MainActor
    static func current(_ env: AppEnvironment) async -> UniboxActionScope? {
        guard let owner = env.session.workspaceOwner else { return nil }
        let identity = await env.api.identity
        guard owner == env.session.workspaceOwner else { return nil }
        return UniboxActionScope(owner: owner, identity: identity, origin: APIClient.originKey())
    }

    /// Still the member, workspace, sign-in and server on screen.
    @MainActor
    func isCurrent(_ env: AppEnvironment) async -> Bool {
        guard owner == env.session.workspaceOwner, origin == APIClient.originKey() else { return false }
        let identity = await env.api.identity
        return identity == self.identity && owner == env.session.workspaceOwner
    }

    /// Runs requests bound to this scope; the client refuses them once any part of it changed.
    @MainActor
    func run<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        guard origin == APIClient.originKey() else { throw RequestScopeError.serverChanged }
        return try await WorkspaceContext.$identity.withValue(identity) {
            try await WorkspaceContext.$owner.withValue(owner) { try await operation() }
        }
    }
}

/// A scheduled send that was no longer waiting when its cancel arrived.
struct UniboxScheduledGone: LocalizedError {
    var errorDescription: String? { "It already went out or was cancelled, so there was nothing to cancel." }
}

// MARK: - Filing

/// Folders a member can file into (`models.FilableFolder`); the server refuses sent, drafts and spam.
enum UniboxFilingFolder: String, CaseIterable, Sendable {
    case inbox, archive, trash

    var verb: String {
        switch self {
        case .inbox: "Move to Inbox"
        case .archive: "Archive"
        case .trash: "Move to Trash"
        }
    }

    var done: String {
        switch self {
        case .inbox: "Moved to Inbox"
        case .archive: "Archived"
        case .trash: "Moved to Trash"
        }
    }

    /// What a long run says while it goes.
    var doing: String {
        switch self {
        case .inbox: "Moving to Inbox"
        case .archive: "Archiving"
        case .trash: "Moving to Trash"
        }
    }

    /// The question asked before filing `count` conversations.
    func question(_ count: Int) -> String {
        let what = count == 1 ? "this conversation" : "\(count.formatted()) conversations"
        return switch self {
        case .inbox: "Move \(what) to Inbox?"
        case .archive: "Archive \(what)?"
        case .trash: "Move \(what) to Trash?"
        }
    }

    var symbol: String {
        switch self {
        case .inbox: "tray.and.arrow.down"
        case .archive: "archivebox"
        case .trash: "trash"
        }
    }

    /// The scope a conversation was filed out of, when the list names one folder.
    static func source(of scope: UniboxScope) -> UniboxFilingFolder? {
        switch scope {
        case let .folder(folder): UniboxFilingFolder(rawValue: folder)
        case .campaignSet, .outsideCampaigns: .inbox
        default: nil
        }
    }

    /// Whether a list in `scope` still shows a conversation filed here.
    func stillShown(in scope: UniboxScope) -> Bool {
        switch scope {
        case .all: self != .trash
        case let .folder(folder): folder == rawValue
        // Every other view reads the working folders, which leave archive and trash out.
        default: self == .inbox
        }
    }
}

/// Filing copy: the store moves at once, and each mailbox follows only with `relay_folder_moves` on.
enum UniboxFilingCopy {
    static func explain(_ folder: UniboxFilingFolder, count: Int) -> String {
        let what = count == 1 ? "Every message in this conversation" : "Every message in these \(count.formatted()) conversations"
        let relay = "Mailboxes set to relay folder moves are updated too; for the rest it changes only in Warmbly."
        switch folder {
        case .archive: return "\(what) moves to Archive. \(relay)"
        case .trash: return "\(what) moves to Trash, including the messages you sent. \(relay) A mailbox may empty its Trash on its own schedule."
        case .inbox: return "\(what) moves back to the Inbox. \(relay)"
        }
    }
}

/// `PATCH /v1/unibox/folder`; the server answers by echoing it.
struct UniboxMoveFolderRequest: Encodable, Sendable {
    var emailIDs: [String] = []
    var threadIDs: [String]
    var folder: String

    enum CodingKeys: String, CodingKey {
        case folder
        case emailIDs = "email_ids"
        case threadIDs = "thread_ids"
    }
}

/// `PATCH /v1/unibox/seen` for whole conversations or messages.
struct UniboxSeenRequest: Encodable, Sendable {
    var emailIDs: [String] = []
    var threadIDs: [String] = []
    var seen: Bool

    enum CodingKeys: String, CodingKey {
        case seen
        case emailIDs = "email_ids"
        case threadIDs = "thread_ids"
    }
}

/// `POST /v1/unibox/snooze` naming several conversations; the server answers with `data`.
struct UniboxBulkSnoozeRequest: Encodable, Sendable {
    var threadIDs: [String]
    var snoozedUntil: Date

    enum CodingKeys: String, CodingKey {
        case threadIDs = "thread_ids"
        case snoozedUntil = "snoozed_until"
    }
}

/// The unibox bulk endpoints refuse more than this many ids per request (`errx.ErrSeenMax`).
enum UniboxBulk {
    static let max = 500
    /// Unsnooze names threads in the query string, so its batches stay short.
    static let queryMax = 100

    static func chunks<T>(_ items: [T], size: Int = max) -> [[T]] {
        stride(from: 0, to: items.count, by: Swift.max(1, size)).map { Array(items[$0 ..< Swift.min($0 + size, items.count)]) }
    }
}

/// A bulk action's outcome; batches run in order and stop at the first failure, so `remaining` was refused or not tried.
struct UniboxBulkResult: Sendable {
    var done: [String] = []
    var remaining: [String] = []
    var error: String?

    var failed: Bool { error != nil }
    var partial: Bool { failed && !done.isEmpty }

    /// One line for a toast or alert, naming how many went through.
    func summary(_ action: String, noun: String = "conversation") -> String {
        let total = done.count + remaining.count
        func count(_ n: Int) -> String { "\(n.formatted()) \(noun)\(n == 1 ? "" : "s")" }
        guard let error else { return "\(action): \(count(done.count))" }
        if done.isEmpty { return "\(action) failed. \(error)" }
        return "\(action): \(done.count.formatted()) of \(total.formatted()) done. \(count(remaining.count)) not changed. \(error)"
    }
}

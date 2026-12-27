import Foundation

// MARK: - Mailbox candidates (From picker)

/// One scored sender from `GET /v1/unibox/compose/candidates`: budget, auth
/// health, and history with the typed recipient feed the score and reasons.
struct ComposeCandidate: Codable, Identifiable, Sendable, Hashable {
    var id: String
    var email: String
    var name: String?
    var provider: String?
    var authState: String?
    var warmupActive: Bool?
    var dailyLimit: Int?
    var sentToday: Int?
    var remainingToday: Int?
    var historyMessages: Int?
    var lastContactAt: Date?
    var score: Int?
    var reasons: [String]?
    var recommended: Bool?

    enum CodingKeys: String, CodingKey {
        case id, email, name, provider, score, reasons, recommended
        case authState = "auth_state"
        case warmupActive = "warmup_active"
        case dailyLimit = "daily_limit"
        case sentToday = "sent_today"
        case remainingToday = "remaining_today"
        case historyMessages = "history_messages"
        case lastContactAt = "last_contact_at"
    }
}

/// Org-wide suppression state for the typed recipient (bounced, complained,
/// or unsubscribed); compose sends to a suppressed address are rejected.
struct ComposeSuppression: Codable, Sendable {
    var reason: String?
}

struct ComposeCandidatesResponse: Codable, Sendable {
    var accounts: [ComposeCandidate]?
    var recommendedAccountID: String?
    var recommendedReason: String?
    var contact: Contact?
    var suppression: ComposeSuppression?

    enum CodingKeys: String, CodingKey {
        case accounts, contact, suppression
        case recommendedAccountID = "recommended_account_id"
        case recommendedReason = "recommended_reason"
    }
}

// MARK: - Send

/// `POST /v1/unibox/compose`; empty `email_account_id` lets the backend pick
/// the best mailbox for the first recipient. With `from_tag_id` set, the
/// auto pick only considers mailboxes carrying that tag.
struct ComposeSendRequest: Encodable, Sendable {
    var emailAccountID: String
    var fromTagID: String?
    var to: [String]
    var cc: [String]?
    var bcc: [String]?
    var subject: String
    var bodyHTML: String?
    var bodyPlain: String?
    var sendMode: String?
    var scheduledAt: Date?

    enum CodingKeys: String, CodingKey {
        case to, cc, bcc, subject
        case emailAccountID = "email_account_id"
        case fromTagID = "from_tag_id"
        case bodyHTML = "body_html"
        case bodyPlain = "body_plain"
        case sendMode = "send_mode"
        case scheduledAt = "scheduled_at"
    }
}

struct ComposeSendResponse: Codable, Sendable {
    var taskID: String?
    var scheduledAt: Date?
    var sendMode: String?
    var accountID: String?
    var accountEmail: String?
    var auto: Bool?
    var pickedReason: String?

    enum CodingKeys: String, CodingKey {
        case auto
        case taskID = "task_id"
        case scheduledAt = "scheduled_at"
        case sendMode = "send_mode"
        case accountID = "account_id"
        case accountEmail = "account_email"
        case pickedReason = "picked_reason"
    }
}

// MARK: - Autosaved drafts

/// `repository.ComposeDraft` — a per-user working copy. The id is
/// client-generated, so autosave is an idempotent PUT of the whole draft.
struct ComposeDraft: Codable, Identifiable, Sendable, Hashable {
    var id: String
    var emailAccountID: String?
    var to: [String]?
    var cc: [String]?
    var bcc: [String]?
    var subject: String?
    var body: String?
    /// Empty while the draft is plain text only.
    var bodyHTML: String?
    var updatedAt: Date?
    var createdAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, to, cc, bcc, subject, body
        case bodyHTML = "body_html"
        case emailAccountID = "email_account_id"
        case updatedAt = "updated_at"
        case createdAt = "created_at"
    }
}

struct ComposeDraftsPage: Codable, Sendable {
    var data: [ComposeDraft]?
}

/// `PUT /v1/unibox/drafts/:id` body.
struct ComposeDraftPayload: Encodable, Sendable, Equatable {
    var emailAccountID: String
    var to: [String]
    var cc: [String]
    var bcc: [String]
    var subject: String
    var body: String
    /// The HTML part; empty while the draft is plain text only.
    var bodyHTML: String = ""

    enum CodingKeys: String, CodingKey {
        case to, cc, bcc, subject, body
        case emailAccountID = "email_account_id"
        case bodyHTML = "body_html"
    }

    /// What the drafts endpoint refuses (`compose_drafts.go`), said before the request.
    var sizeProblem: String? {
        if body.utf8.count > ComposerBody.partByteLimit || bodyHTML.utf8.count > ComposerBody.partByteLimit {
            return "Not saved: the message is over 100 KB."
        }
        if subject.utf8.count > 1000 { return "Not saved: the subject is too long." }
        if to.count > 100 || cc.count > 100 || bcc.count > 100 { return "Not saved: more than 100 recipients in one field." }
        return nil
    }

    /// The payload as a draft row, for reopening it in a window.
    func draft(id: String, createdAt: Date?, updatedAt: Date?) -> ComposeDraft {
        ComposeDraft(
            id: id, emailAccountID: emailAccountID.isEmpty ? nil : emailAccountID, to: to, cc: cc, bcc: bcc,
            subject: subject, body: body, bodyHTML: bodyHTML.isEmpty ? nil : bodyHTML,
            updatedAt: updatedAt, createdAt: createdAt
        )
    }

    var isEmpty: Bool {
        to.isEmpty && cc.isEmpty && bcc.isEmpty
            && subject.trimmingCharacters(in: .whitespaces).isEmpty
            && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && bodyHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - Grounded AI draft

/// `POST /v1/unibox/compose/draft` request; the server grounds the draft in
/// the recipient's contact record, correspondence history, and org voice.
struct ComposeAIDraftRequest: Encodable, Sendable {
    var to: String?
    var subject: String?
    var instruction: String?
}

struct ComposeGrounding: Codable, Sendable {
    var contact: Bool?
    var history: Int?
    var voiceProfile: Bool?

    enum CodingKeys: String, CodingKey {
        case contact, history
        case voiceProfile = "voice_profile"
    }
}

/// Exactly one of `text` / `question` is set: a ready draft, or a clarifying
/// question when the model genuinely cannot tell what the email is for.
struct ComposeAIDraftResponse: Codable, Sendable {
    var text: String?
    var question: String?
    var grounding: ComposeGrounding?
    var creditsRemaining: Int?
    var creditsCharged: Int?
    /// What the call cost the balance; nil from a backend before the balance.
    var chargedUSD: Double?
    var tokensUsed: Int?
    var model: String?

    enum CodingKeys: String, CodingKey {
        case text, question, grounding, model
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

    /// "Grounded in contact · 6 past emails · voice profile".
    var groundingLine: String? {
        guard let grounding else { return nil }
        var parts: [String] = []
        if grounding.contact == true { parts.append("contact") }
        if let history = grounding.history, history > 0 {
            parts.append("\(history) past email\(history == 1 ? "" : "s")")
        }
        if grounding.voiceProfile == true { parts.append("voice profile") }
        guard !parts.isEmpty else { return nil }
        return "Grounded in " + parts.joined(separator: " · ")
    }
}

// MARK: - Partner pause

/// What the composer says while the workspace's reseller has paused it; reads stay on, writes stop.
@MainActor
enum ComposePause {
    /// The pause, when the open workspace is the one paused; nil otherwise.
    static func partner(_ session: SessionStore) -> PartnerManaged? {
        guard let partner = session.partnerManaged, partner.paused else { return nil }
        return partner
    }

    static func composerNotice(_ session: SessionStore) -> String {
        let raw = partner(session)?.brand ?? "your reseller"
        let brand = raw.prefix(1).uppercased() + raw.dropFirst()
        let lead = partner(session)?.cancelled == true ? "\(brand) cancelled this workspace" : "\(brand) paused this workspace"
        return "\(lead). Sending, AI writing and saving to Drafts are off. Your text stays in this window, and on this device in memory if you close it, until you sign out or the app quits."
    }

    static func draftsNotice(_ session: SessionStore) -> String {
        let brand = partner(session)?.brand ?? "your reseller"
        return "This workspace is paused by \(brand). Drafts can be opened and read, not deleted, and unsaved edits stay on this device."
    }
}

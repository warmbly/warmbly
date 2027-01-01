import Foundation

// MARK: - Sessions

/// `models.PendingAgentTool` — a risky tool paused for human approval.
struct AgentPendingTool: Codable, Sendable, Hashable {
    /// App-side identity of this card, so a reload or teammate's answer never reuses a stale one.
    var localID = UUID()
    var messageID: String?
    var toolCallID: String?
    var toolName: String?
    var risk: String?
    var argsSummary: String?
    /// Every argument as indented JSON with sorted keys, capped server-side.
    var arguments: String?
    var argumentsTruncated: Bool?
    /// What a send will do: sender, recipients, subject and body.
    var preview: AgentSendPreview?
    /// Only a settings manager is offered "Always allow", and never for tools that always ask.
    var alwaysAllowOffered: Bool?

    enum CodingKeys: String, CodingKey {
        case risk, arguments, preview
        case argumentsTruncated = "arguments_truncated"
        case alwaysAllowOffered = "always_allow_offered"
        case messageID = "message_id"
        case toolCallID = "tool_call_id"
        case toolName = "tool_name"
        case argsSummary = "args_summary"
    }
}

/// `models.AgentSendPreview`: the resolved send awaiting approval.
struct AgentSendPreview: Codable, Sendable, Hashable {
    var from: String?
    var to: [String]?
    var subject: String?
    var body: String?
    var bodyHTML: String?

    enum CodingKeys: String, CodingKey {
        case from, to, subject, body
        case bodyHTML = "body_html"
    }
}

struct AgentSessionContext: Codable, Sendable, Hashable {
    var page: String?
    var resource: String?
    var model: String?
    var freeModel: Bool?
    var pending: AgentPendingTool?

    enum CodingKeys: String, CodingKey {
        case page, resource, model, pending
        case freeModel = "free_model"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        page = try? c.decodeIfPresent(String.self, forKey: .page)
        resource = try? c.decodeIfPresent(String.self, forKey: .resource)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        freeModel = try? c.decodeIfPresent(Bool.self, forKey: .freeModel)
        // An unreadable approval still marks the conversation as waiting, never as clear.
        let decoded = try? c.decodeIfPresent(AgentPendingTool.self, forKey: .pending)
        if let decoded {
            pending = decoded
        } else if c.contains(.pending), (try? c.decodeNil(forKey: .pending)) == false {
            pending = AgentPendingTool()
        }
    }
}

/// `models.AgentSession` — one assistant conversation. `userName` is present
/// only in workspaces with shared assistant history enabled.
struct AgentSession: Codable, Identifiable, Sendable {
    var id: String
    var orgID: String?
    var userID: String?
    var userName: String?
    var title: String?
    var context: AgentSessionContext?
    var createdAt: Date?
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, title, context
        case orgID = "org_id"
        case userID = "user_id"
        case userName = "user_name"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    var displayTitle: String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "Untitled" : trimmed
    }
}

extension AgentSession: Hashable {
    static func == (lhs: AgentSession, rhs: AgentSession) -> Bool {
        lhs.id == rhs.id && lhs.updatedAt == rhs.updatedAt
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(updatedAt)
    }
}

struct AgentSessionsPage: Codable, Sendable {
    var data: [AgentSession]?
    var pagination: Pagination?
}

struct AgentSessionCreateRequest: Encodable, Sendable {
    var page: String?
    var resource: String?
}

// MARK: - Transcript (GET /ai/sessions/:id/messages)

/// `aiagent.HydratedBlock` — one text passage or tool step within a turn.
struct AgentTranscriptBlock: Codable, Sendable {
    var kind: String?
    var text: String?
    var tool: String?
    var argsSummary: String?
    var result: String?
    var entityType: String?
    var entityID: String?
    var openURL: String?
    var done: Bool?

    enum CodingKeys: String, CodingKey {
        case kind, text, tool, result, done
        case argsSummary = "args_summary"
        case entityType = "entity_type"
        case entityID = "entity_id"
        case openURL = "open_url"
    }
}

struct AgentTranscriptTurn: Codable, Sendable {
    var role: String?
    var blocks: [AgentTranscriptBlock]?
}

struct AgentTranscriptResponse: Codable, Sendable {
    var title: String?
    var turns: [AgentTranscriptTurn]?
    var pending: AgentPendingTool?
    var freeModel: Bool?

    enum CodingKeys: String, CodingKey {
        case title, turns, pending
        case freeModel = "free_model"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        turns = try c.decodeIfPresent([AgentTranscriptTurn].self, forKey: .turns)
        freeModel = try? c.decodeIfPresent(Bool.self, forKey: .freeModel)
        // A pending call the app can't read becomes an empty one: no tool, no call id, never approvable.
        if let decoded = try? c.decodeIfPresent(AgentPendingTool.self, forKey: .pending) {
            pending = decoded
        } else if c.contains(.pending), (try? c.decodeNil(forKey: .pending)) == false {
            pending = AgentPendingTool()
        }
    }
}

// MARK: - SSE stream

/// `aiagent.StreamEvent` — one `data:` frame of the message/approve stream.
/// `type` is one of: text, text_delta, tool_start, tool_result,
/// approval_required, iteration, done, error.
struct AgentStreamEvent: Codable, Sendable {
    var type: String
    var text: String?
    var tool: String?
    var risk: String?
    var argsSummary: String?
    var toolCallID: String?
    var result: String?
    var iteration: Int?
    var creditsRemaining: Int?
    var budget: Int?
    var freeModel: Bool?
    var code: String?
    var message: String?
    var entityType: String?
    var entityID: String?
    var openURL: String?
    /// The workspace balance in dollars after the step (read-only status).
    var balanceUSD: Double?
    var arguments: String?
    var argumentsTruncated: Bool?
    var preview: AgentSendPreview?
    var alwaysAllowOffered: Bool?
    /// A tool_secret's values: shown once to the member, never stored or sent back.
    var secrets: [String: String]?

    enum CodingKeys: String, CodingKey {
        case type, text, tool, risk, result, iteration, budget, code, message, arguments, preview, secrets
        case balanceUSD = "balance_usd"
        case argumentsTruncated = "arguments_truncated"
        case alwaysAllowOffered = "always_allow_offered"
        case argsSummary = "args_summary"
        case toolCallID = "tool_call_id"
        case creditsRemaining = "credits_remaining"
        case freeModel = "free_model"
        case entityType = "entity_type"
        case entityID = "entity_id"
        case openURL = "open_url"
    }
}

struct AgentMessageRequest: Encodable, Sendable {
    var messageID: String
    var text: String
    var page: String?
    var resource: String?

    enum CodingKeys: String, CodingKey {
        case text, page, resource
        case messageID = "message_id"
    }
}

struct AgentApproveRequest: Encodable, Sendable {
    var decision: String
    /// The paused call being decided; the server refuses an approval without it.
    var toolCallID: String

    enum CodingKeys: String, CodingKey {
        case decision
        case toolCallID = "tool_call_id"
    }
}

// MARK: - Display helpers

enum AgentToolDisplay {
    /// "create_campaign_draft" -> "Create campaign draft".
    static func label(_ tool: String?) -> String {
        guard let tool, !tool.isEmpty else { return "Tool" }
        let words = tool.split(separator: "_").map(String.init)
        guard let first = words.first else { return tool }
        return ([first.capitalized] + words.dropFirst()).joined(separator: " ")
    }
}

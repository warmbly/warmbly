import Foundation

/// Client reports covering exactly one campaign; any doubt about the list (bad page, id, duplicate, unreachable rest) is an error.
enum CampaignReportLookup {
    static let unreadable = WorkspaceIssue("The list of reports came back in a shape that couldn't be checked, so nothing was created.")
    static let duplicated = WorkspaceIssue("The list of reports named the same report twice, so it couldn't be checked and nothing was created.")
    static let tooMany = WorkspaceIssue("There are more reports than could be checked, so a new one wasn't offered.")

    static func matches(_ api: APIClient, campaign: String) async throws -> [WorkspaceDocument] {
        let query = WorkspaceQuery("reports", query: ["limit": "100"])
        var cursor: String?
        var cursors: Set<String> = []
        var ids: Set<String> = []
        var found: [WorkspaceDocument] = []
        // The server caps reports at 200 a workspace; the margin covers a cap raised later.
        for _ in 0 ..< 10 {
            try Task.checkCancellation()
            let page = try await query.fetch(api, cursor: cursor)
            guard case let .array(items)? = page.root["data"], items.count == page.rows.count else { throw unreadable }
            for row in page.rows {
                guard let id = UUID(uuidString: row.recordID) else { throw unreadable }
                guard ids.insert(id.uuidString).inserted else { throw duplicated }
                if CampaignReportName.coversOnly(row, campaign: campaign) { found.append(row) }
            }
            if page.incomplete { throw WorkspaceQuery.incompletePage }
            guard !page.next.isEmpty else { return found }
            guard cursors.insert(page.next).inserted else { throw WorkspaceQuery.repeatedCursor }
            cursor = page.next
        }
        throw tooMany
    }
}

/// A confirmed report creation with its bytes and key, resent only while the key guarantees the first answer.
struct CampaignReportAttempt {
    /// Server, sign-in, workspace, role, grants and campaign at confirmation.
    struct Context: Equatable {
        let owner: WorkspaceOwner
        let shell: String
        let origin: String
        let identity: Int
        let campaignID: String
    }

    enum State: Equatable {
        /// Confirmed and not yet answered for.
        case confirmed
        /// No answer arrived; the same bytes and key ask for the first answer.
        case unanswered
        /// The server is still working on the first try.
        case processing
        /// The server can't say, or the answer didn't show the report: read the reports before anything else.
        case unknown
    }

    let context: Context
    let name: String
    let body: Data
    let key = UUID().uuidString
    private(set) var firstSent: Date?
    private(set) var state: State = .confirmed

    init(context: Context, name: String, body: Data) {
        self.context = context
        self.name = name
        self.body = body
    }

    /// It may have reached the server.
    var sent: Bool { firstSent != nil }

    /// Within `SendAttempt.keyLifetime` of the first try, with a clock that hasn't moved back.
    var keyLive: Bool {
        guard let firstSent else { return true }
        let age = Date.now.timeIntervalSince(firstSent)
        return age >= 0 && age < SendAttempt.keyLifetime
    }

    /// The same request may go out again and can only return the first answer.
    var resendable: Bool { state != .unknown && keyLive }

    mutating func dispatching() {
        if firstSent == nil { firstSent = .now }
    }

    mutating func doubt() { state = .unknown }

    /// Records a failed try. True when it is over and created nothing, so the member decides afresh.
    mutating func failed(_ error: Error) -> Bool {
        switch SendAttempt.classify(error) {
        case .notSent:
            // A refusal before the key was read (sign-in, role, rate) says nothing about an earlier try.
            if state == .confirmed { return true }
            return Self.answersForKey(error)
        case .retrySafe:
            if state != .unknown { state = .unanswered }
        case .processing:
            if state != .unknown { state = .processing }
        case .unknown:
            state = .unknown
        }
        return false
    }

    private static func answersForKey(_ error: Error) -> Bool {
        guard case let APIError.server(status, _) = error else { return false }
        return status != 401 && status != 403 && status != 428 && status != 429
    }

    /// What the sheet says while this attempt is unresolved.
    var status: String {
        switch state {
        case .confirmed:
            "Creating “\(name)”…"
        case .unanswered:
            keyLive
                ? "No answer came back for “\(name)”, so it may already exist. Check and finish reads the reports first, then asks for the same request’s answer, so it can’t make a second one."
                : "No answer came back for “\(name)” and too long has passed to ask for it. Check the reports before creating anything."
        case .processing:
            "The server is still working on “\(name)”. Check and finish reads the reports first, then asks how it ended."
        case .unknown:
            "It isn’t known whether “\(name)” was created. Check the reports before creating anything."
        }
    }
}

import SwiftUI

// MARK: - Chat

/// One open assistant conversation: sends messages over the SSE stream
/// (`POST /ai/sessions/:id/messages`), folds text deltas and tool steps into
/// turn/block state as they arrive, pauses on approval_required, and resumes
/// through `/approve`. Cancelling the stream task aborts the request, which
/// cancels the run server-side (the stop mechanism).
@MainActor
@Observable
final class AssistantChatStore {
    struct Block: Identifiable {
        enum Kind { case text, tool }

        let id = UUID()
        var kind: Kind
        var text = ""
        /// Still receiving deltas; the closing full-text event clears it.
        var live = false
        var tool: String?
        var argsSummary: String?
        var result: String?
        var entityType: String?
        var entityID: String?
        var openURL: String?
        var done = false
        /// Shown once under the step that returned it; never persisted or sent to Remie.
        var secrets: [String: String]?
    }

    struct Turn: Identifiable {
        let id = UUID()
        var role: String
        var blocks: [Block]
    }

    private(set) var session: AgentSession?
    private(set) var title: String?
    private(set) var turns: [Turn] = []
    private(set) var pending: AgentPendingTool?
    private(set) var isStreaming = false
    private(set) var isLoadingTranscript = false
    private(set) var freeModel = false
    private(set) var creditsRemaining: Int?
    /// The workspace balance after the last step, shown as a neutral read-only status.
    private(set) var balanceUSD: Double?
    /// The last run stopped because the workspace has no AI balance left.
    private(set) var balanceExhausted = false
    private(set) var errorMessage: String?
    /// A neutral status that is not a failure, such as a teammate answering the approval first.
    private(set) var notice: String?
    /// The live run's start, step and step budget, for the working status.
    private(set) var runStartedAt: Date?
    private(set) var iteration = 0
    private(set) var budget = 0
    /// The member and workspace this conversation belongs to; every call it makes is bound to them.
    private(set) var owner: WorkspaceOwner?

    private var streamTask: Task<Void, Never>?
    /// Only the newest run and the newest transcript load may change state.
    private var runID = UUID()
    private var loadID = UUID()
    /// The run paused on an approval the app couldn't read, or a teammate answered it; reload when it ends.
    private var reloadWhenRunEnds = false

    var isEmpty: Bool { turns.isEmpty && session == nil }

    // MARK: Lifecycle

    func newChat() {
        stop()
        loadID = UUID()
        isLoadingTranscript = false
        session = nil
        title = nil
        turns = []
        pending = nil
        owner = nil
        freeModel = false
        errorMessage = nil
        notice = nil
        balanceExhausted = false
        creditsRemaining = nil
        balanceUSD = nil
    }

    /// Rehydrates a conversation from its persisted transcript, matching the
    /// shape the live stream would have produced.
    func open(_ api: APIClient, session: AgentSession, owner: WorkspaceOwner?) async {
        stop()
        let load = UUID()
        loadID = load
        self.session = session
        self.owner = owner
        title = session.displayTitle
        turns = []
        pending = nil
        errorMessage = nil
        notice = nil
        isLoadingTranscript = true
        do {
            guard let owner else { throw RequestScopeError.workspaceUnconfirmed }
            let transcript: AgentTranscriptResponse = try await WorkspaceContext.$owner.withValue(owner) {
                try await api.get("ai/sessions/\(session.id)/messages")
            }
            guard load == loadID else { return }
            title = transcript.title.flatMap { $0.isEmpty ? nil : $0 } ?? title
            pending = transcript.pending
            freeModel = transcript.freeModel ?? false
            turns = (transcript.turns ?? []).map { turn in
                Turn(role: turn.role ?? "assistant", blocks: (turn.blocks ?? []).map { block in
                    Block(
                        kind: block.kind == "tool" ? .tool : .text,
                        text: block.text ?? "",
                        tool: block.tool,
                        argsSummary: block.argsSummary,
                        result: block.result,
                        entityType: block.entityType,
                        entityID: block.entityID,
                        openURL: block.openURL,
                        done: block.done ?? true
                    )
                })
            }
        } catch {
            guard load == loadID else { return }
            errorMessage = friendlyError(error)
        }
        isLoadingTranscript = false
    }

    /// Opens one conversation by id; false, with no request, when the id is not a session id.
    @discardableResult
    func open(_ api: APIClient, sessionID: String, owner: WorkspaceOwner?) async -> Bool {
        let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = UUID(uuidString: trimmed) else {
            newChat()
            errorMessage = "That conversation link isn't valid."
            return false
        }
        await open(api, session: AgentSession(id: id.uuidString.lowercased()), owner: owner)
        return true
    }

    /// Reads the open conversation again, for a stale or unreadable approval.
    func reload(_ api: APIClient, owner: WorkspaceOwner?) async {
        guard let session, !isStreaming, let owner, owner == self.owner else { return }
        await open(api, session: session, owner: owner)
    }

    func stop() {
        streamTask?.cancel()
        streamTask = nil
        runID = UUID()
        endRun()
    }

    /// Drops every one-time secret from the transcript; called when it leaves the screen.
    func purgeSecrets() {
        for turn in turns.indices {
            for block in turns[turn].blocks.indices where turns[turn].blocks[block].secrets != nil {
                turns[turn].blocks[block].secrets = nil
            }
        }
    }

    func clearNotice() { notice = nil }

    // MARK: Sending

    func send(_ api: APIClient, text: String, page: String? = nil, resource: String? = nil, owner: WorkspaceOwner?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isStreaming, !isLoadingTranscript, pending == nil else { return }
        guard let owner else {
            errorMessage = RequestScopeError.workspaceUnconfirmed.localizedDescription
            return
        }
        guard session == nil || self.owner == owner else {
            errorMessage = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        self.owner = owner
        errorMessage = nil
        notice = nil
        balanceExhausted = false
        withAnimation(.snappy) {
            turns.append(Turn(role: "user", blocks: [Block(kind: .text, text: trimmed, done: true)]))
        }
        let run = beginRun()
        streamTask = Task {
            do {
                try await WorkspaceContext.$owner.withValue(owner) {
                    try await self.runMessage(api, text: trimmed, page: page, resource: resource, run: run)
                }
            } catch is CancellationError {
                // Stop already cleaned up.
            } catch {
                guard run == runID, !Task.isCancelled else { return }
                errorMessage = friendlyError(error)
            }
            finishRun(run, api: api)
        }
    }

    /// Creates the conversation on first send, then streams the reply; runs inside the conversation's owner.
    private func runMessage(_ api: APIClient, text: String, page: String?, resource: String?, run: UUID) async throws {
        if session == nil {
            let created: AgentSession = try await api.post(
                "ai/sessions",
                body: AgentSessionCreateRequest(page: page, resource: resource)
            )
            guard run == runID else { return }
            session = created
        }
        guard let sessionID = session?.id else { throw APIError.notConfigured }
        let stream = try await api.stream(
            "ai/sessions/\(sessionID)/messages",
            body: AgentMessageRequest(messageID: UUID().uuidString, text: text, page: page, resource: resource)
        )
        await consume(stream, run: run)
    }

    /// Answers the paused tool for the shown call, member and workspace, rechecked by `RemieApprovalPolicy`; refusals are reported.
    func decide(_ api: APIClient, decision: AgentDecision, toolCallID: String, owner: WorkspaceOwner?) {
        guard let sessionID = session?.id, !isStreaming, !isLoadingTranscript, let paused = pending else { return }
        guard let owner, owner == self.owner else {
            errorMessage = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        guard let callID = paused.toolCallID, !callID.isEmpty, callID == toolCallID else {
            errorMessage = "This approval changed. Reload the conversation to see its current state."
            return
        }
        guard RemieApprovalPolicy.permits(decision, for: paused) else {
            errorMessage = RemieApprovalPolicy.verdict(paused).explanation
                ?? "This answer isn't available for this action in the app."
            return
        }
        withAnimation(.snappy) { pending = nil }
        errorMessage = nil
        notice = nil
        balanceExhausted = false
        let run = beginRun()
        streamTask = Task {
            do {
                try await WorkspaceContext.$owner.withValue(owner) {
                    try await self.runDecision(api, sessionID: sessionID, decision: decision, callID: callID, run: run)
                }
            } catch is CancellationError {
            } catch let error as RequestScopeError {
                // The workspace or account changed; this conversation no longer belongs here, and its approval is not kept.
                guard run == runID else { return }
                errorMessage = error.localizedDescription
            } catch {
                guard run == runID, !Task.isCancelled, self.owner == owner else { return }
                errorMessage = friendlyError(error)
                // The server refused the request before claiming the call, so it is still waiting.
                withAnimation(.snappy) { pending = paused }
            }
            finishRun(run, api: api)
        }
    }

    private func runDecision(_ api: APIClient, sessionID: String, decision: AgentDecision, callID: String, run: UUID) async throws {
        let stream = try await api.stream(
            "ai/sessions/\(sessionID)/approve",
            body: AgentApproveRequest(decision: decision.rawValue, toolCallID: callID)
        )
        await consume(stream, run: run)
    }

    // MARK: Event folding

    private func consume(_ stream: AsyncThrowingStream<Data, Error>, run: UUID) async {
        do {
            for try await data in stream {
                guard !Task.isCancelled, run == runID else { return }
                guard let event = try? APIClient.decoder.decode(AgentStreamEvent.self, from: data) else {
                    noteUnreadable(data)
                    continue
                }
                apply(event)
            }
        } catch {
            guard !Task.isCancelled, run == runID else { return }
            if errorMessage == nil { errorMessage = friendlyError(error) }
        }
    }

    /// Skips undecodable frames, except an approval, which is flagged and resolved from saved state when the run ends.
    private func noteUnreadable(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "approval_required" else { return }
        // Only the call id is kept: enough to Skip, never enough to approve.
        withAnimation(.snappy) { pending = AgentPendingTool(toolCallID: object["tool_call_id"] as? String) }
        reloadWhenRunEnds = true
    }

    private func apply(_ event: AgentStreamEvent) {
        switch event.type {
        case "text_delta":
            appendDelta(event.text ?? "")
        case "text":
            closeTextBlock(with: event.text ?? "")
        case "tool_start":
            withAnimation(.snappy) {
                appendBlock(Block(
                    kind: .tool,
                    tool: event.tool,
                    argsSummary: event.argsSummary
                ))
            }
        case "tool_result":
            completeTool(event)
        case "approval_required":
            withAnimation(.snappy) {
                pending = AgentPendingTool(
                    toolCallID: event.toolCallID,
                    toolName: event.tool,
                    risk: event.risk,
                    argsSummary: event.argsSummary,
                    arguments: event.arguments,
                    argumentsTruncated: event.argumentsTruncated,
                    preview: event.preview,
                    alwaysAllowOffered: event.alwaysAllowOffered
                )
            }
        case "tool_secret":
            attachSecrets(event)
        case "iteration":
            if let balance = event.balanceUSD { balanceUSD = balance }
            if let credits = event.creditsRemaining { creditsRemaining = credits }
            if let step = event.iteration { iteration = step }
            if let total = event.budget { budget = total }
        case "done":
            if let balance = event.balanceUSD { balanceUSD = balance }
            if let credits = event.creditsRemaining { creditsRemaining = credits }
            if let free = event.freeModel { freeModel = free }
        case "error":
            if let balance = event.balanceUSD { balanceUSD = balance }
            if event.code == "insufficient_credits" {
                balanceExhausted = true
                errorMessage = Self.balanceStatus
            } else if event.code == "approval_not_pending" {
                // Someone else answered it, or it expired; show what the conversation holds now.
                withAnimation(.snappy) { pending = nil }
                notice = "This action was already answered or is no longer waiting. Showing the latest state."
                reloadWhenRunEnds = true
            } else {
                errorMessage = event.message ?? "Something went wrong."
            }
        default:
            break
        }
    }

    #if DEBUG
    /// Plays a scripted run through the real event folding, like the web's dev demo.
    func playDemo(approval: Bool) {
        guard !isStreaming else { return }
        errorMessage = nil
        withAnimation(.snappy) {
            turns.append(Turn(role: "user", blocks: [Block(kind: .text, text: "Which mailboxes need attention?", done: true)]))
        }
        let run = beginRun()
        let reply = "Two mailboxes need a look. **anna@sunrise.io** is landing in spam at 14% on Gmail, so I'd lower its daily volume for a week. **mark@sunrise.io** failed to sync twice today with an auth error; reconnecting it should fix that.\n\n- Lower anna's cold limit from 50 to 30\n- Reconnect mark's mailbox"
        streamTask = Task {
            @MainActor func step(_ ms: Int, _ event: AgentStreamEvent) async throws {
                try await Task.sleep(for: .milliseconds(ms))
                apply(event)
            }
            do {
                try await step(900, AgentStreamEvent(type: "iteration", iteration: 1, creditsRemaining: 4820, budget: 8))
                try await step(300, AgentStreamEvent(type: "tool_start", tool: "list_email_accounts", argsSummary: "status: all"))
                try await step(1300, AgentStreamEvent(type: "tool_result", tool: "list_email_accounts", result: "12 mailboxes"))
                try await step(200, AgentStreamEvent(type: "tool_start", tool: "get_dashboard_analytics", argsSummary: "last 7 days"))
                try await step(1200, AgentStreamEvent(type: "tool_result", tool: "get_dashboard_analytics", result: "inbox rate 91%"))
                try await step(200, AgentStreamEvent(type: "tool_start", tool: "get_advisor_summary"))
                try await step(1000, AgentStreamEvent(type: "tool_result", tool: "get_advisor_summary", result: "2 open findings"))
                try await step(400, AgentStreamEvent(type: "iteration", iteration: 2, creditsRemaining: 4811, budget: 8))
                var sent = ""
                for word in reply.split(separator: " ", omittingEmptySubsequences: false) {
                    let chunk = (sent.isEmpty ? "" : " ") + word
                    sent += chunk
                    try await step(45, AgentStreamEvent(type: "text_delta", text: chunk))
                }
                try await step(100, AgentStreamEvent(type: "text", text: reply))
                if approval {
                    try await step(600, AgentStreamEvent(
                        type: "approval_required",
                        tool: "update_email_account",
                        risk: "write",
                        argsSummary: "email: anna@sunrise.io\ncampaign_limit: 50 -> 30",
                        toolCallID: "demo"
                    ))
                } else {
                    try await step(200, AgentStreamEvent(type: "done", creditsRemaining: 4807))
                }
            } catch {}
            finishRun(run, api: nil)
        }
    }
    #endif

    /// Starts a run that owns the streaming state until it ends or a newer one replaces it.
    private func beginRun() -> UUID {
        let run = UUID()
        runID = run
        reloadWhenRunEnds = false
        runStartedAt = .now
        iteration = 0
        budget = 0
        isStreaming = true
        return run
    }

    /// Ends a run if it is still the current one, then reads the saved state when the run asked for it.
    private func finishRun(_ run: UUID, api: APIClient?) {
        guard run == runID else { return }
        endRun()
        streamTask = nil
        guard reloadWhenRunEnds else { return }
        reloadWhenRunEnds = false
        guard let api, let session, let owner else { return }
        let note = notice
        Task {
            // A new chat or another account since the run ended owns the screen; nothing is reopened into it.
            guard self.session?.id == session.id, self.owner == owner, !isStreaming else { return }
            await open(api, session: session, owner: owner)
            if note != nil, notice == nil { notice = note }
        }
    }

    private func ensureAssistantTurn() -> Int {
        if let last = turns.indices.last, turns[last].role == "assistant" {
            return last
        }
        turns.append(Turn(role: "assistant", blocks: []))
        return turns.indices.last!
    }

    private func appendBlock(_ block: Block) {
        let turn = ensureAssistantTurn()
        turns[turn].blocks.append(block)
    }

    private func appendDelta(_ delta: String) {
        let turn = ensureAssistantTurn()
        if let last = turns[turn].blocks.indices.last,
           turns[turn].blocks[last].kind == .text, turns[turn].blocks[last].live {
            turns[turn].blocks[last].text += delta
            return
        }
        var block = Block(kind: .text, text: delta)
        block.live = true
        turns[turn].blocks.append(block)
    }

    /// The authoritative full text always closes a block; it replaces the
    /// delta-built text so chunky providers still end up exact.
    private func closeTextBlock(with text: String) {
        let turn = ensureAssistantTurn()
        if let last = turns[turn].blocks.indices.last,
           turns[turn].blocks[last].kind == .text, turns[turn].blocks[last].live {
            turns[turn].blocks[last].text = text
            turns[turn].blocks[last].live = false
            turns[turn].blocks[last].done = true
            return
        }
        var block = Block(kind: .text, text: text)
        block.done = true
        turns[turn].blocks.append(block)
    }

    /// Pins a step's one-time secret to the step that produced it.
    private func attachSecrets(_ event: AgentStreamEvent) {
        guard let secrets = event.secrets, !secrets.isEmpty else { return }
        let turn = ensureAssistantTurn()
        let index = turns[turn].blocks.lastIndex { block in
            block.kind == .tool && (event.tool == nil || block.tool == event.tool)
        }
        if let index {
            turns[turn].blocks[index].secrets = secrets
        } else {
            var block = Block(kind: .tool, tool: event.tool, done: true)
            block.secrets = secrets
            turns[turn].blocks.append(block)
        }
    }

    private func completeTool(_ event: AgentStreamEvent) {
        let turn = ensureAssistantTurn()
        let index = turns[turn].blocks.lastIndex { block in
            block.kind == .tool && !block.done && (event.tool == nil || block.tool == event.tool)
        }
        guard let index else { return }
        withAnimation(.snappy) {
            turns[turn].blocks[index].result = event.result
            turns[turn].blocks[index].entityType = event.entityType
            turns[turn].blocks[index].entityID = event.entityID
            turns[turn].blocks[index].openURL = event.openURL
            turns[turn].blocks[index].done = true
        }
    }

    /// Ends the streaming state and settles any half-open blocks.
    private func endRun() {
        isStreaming = false
        guard let turn = turns.indices.last, turns[turn].role == "assistant" else { return }
        for index in turns[turn].blocks.indices where turns[turn].blocks[index].live {
            turns[turn].blocks[index].live = false
            turns[turn].blocks[index].done = true
        }
    }

    /// Neutral status for an empty AI balance. Billing is read-only on mobile.
    static let balanceStatus = "The workspace has no AI balance left, so Remie paused. A workspace owner can review billing."

    private func friendlyError(_ error: Error) -> String {
        if let apiError = error as? APIError {
            switch apiError {
            case let .server(status, payload):
                if status == 402 || payload?.code == "insufficient_credits" {
                    balanceExhausted = true
                    return Self.balanceStatus
                }
                return payload?.message ?? apiError.localizedDescription
            case .rateLimited:
                return "AI usage limit reached, try again later."
            default:
                return apiError.localizedDescription
            }
        }
        return error.localizedDescription
    }
}

// MARK: - History

/// The member's conversation list (`GET /ai/sessions`, newest first), grouped
/// into Today / Yesterday / This week / Earlier with a client-side title
/// filter — the mobile mirror of the web history rail.
@MainActor
@Observable
final class AssistantHistoryStore {
    private(set) var sessions: [AgentSession] = []
    private(set) var nextCursor: String?
    private(set) var hasMore = false
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?
    /// The member and workspace the list belongs to; a list from another is dropped, never merged.
    private(set) var owner: WorkspaceOwner?

    var query = ""

    func load(_ api: APIClient, owner: WorkspaceOwner?) async {
        if owner != self.owner {
            sessions = []
            nextCursor = nil
            hasMore = false
            hasLoaded = false
            errorMessage = nil
            actionError = nil
            self.owner = owner
        }
        guard let owner else { return }
        isLoading = true
        defer { if self.owner == owner { isLoading = false } }
        do {
            let page: AgentSessionsPage = try await WorkspaceContext.$owner.withValue(owner) {
                try await api.get("ai/sessions", query: ["limit": "50"])
            }
            guard self.owner == owner else { return }
            withAnimation(.snappy) {
                sessions = page.data ?? []
                nextCursor = page.pagination?.nextCursor
                hasMore = page.pagination?.hasMore ?? false
            }
            errorMessage = nil
            hasLoaded = true
        } catch {
            guard self.owner == owner else { return }
            if !hasLoaded { errorMessage = error.localizedDescription }
        }
    }

    func loadMore(_ api: APIClient) async {
        guard hasMore, let cursor = nextCursor, !isLoading, let owner else { return }
        do {
            let page: AgentSessionsPage = try await WorkspaceContext.$owner.withValue(owner) {
                try await api.get("ai/sessions", query: ["limit": "50", "cursor": cursor])
            }
            guard self.owner == owner else { return }
            let fresh = (page.data ?? []).filter { new in !sessions.contains(where: { $0.id == new.id }) }
            withAnimation(.snappy) {
                sessions.append(contentsOf: fresh)
                nextCursor = page.pagination?.nextCursor
                hasMore = page.pagination?.hasMore ?? false
            }
        } catch {
            // Sentinel row retries on next appear.
        }
    }

    /// A delete or clear the server refused, shown over the list without dropping it.
    var actionError: String?

    /// Deletes one conversation, only in the member's workspace the list was loaded for.
    func delete(_ api: APIClient, id: String, owner: WorkspaceOwner?) async {
        guard let owner, owner == self.owner else {
            actionError = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        do {
            _ = try await WorkspaceContext.$owner.withValue(owner) {
                try await api.change(.delete, "ai/sessions/\(id)")
            }
            guard self.owner == owner else { return }
            withAnimation(.snappy) { sessions.removeAll { $0.id == id } }
        } catch {
            guard self.owner == owner else { return }
            actionError = error.localizedDescription
        }
    }

    /// Wipes every conversation the member owns in this workspace.
    func clearAll(_ api: APIClient, owner: WorkspaceOwner?) async {
        guard let owner, owner == self.owner else {
            actionError = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        do {
            _ = try await WorkspaceContext.$owner.withValue(owner) {
                try await api.change(.delete, "ai/sessions")
            }
        } catch {
            guard self.owner == owner else { return }
            actionError = error.localizedDescription
            return
        }
        guard self.owner == owner else { return }
        withAnimation(.snappy) {
            sessions = []
            nextCursor = nil
            hasMore = false
        }
    }

    var filtered: [AgentSession] {
        let trimmed = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty else { return sessions }
        return sessions.filter { $0.displayTitle.lowercased().contains(trimmed) }
    }

    /// Today / Yesterday / This week / Earlier, in that order.
    var grouped: [(title: String, sessions: [AgentSession])] {
        let calendar = Calendar.current
        var buckets: [String: [AgentSession]] = [:]
        for session in filtered {
            let date = session.updatedAt ?? session.createdAt ?? .distantPast
            let key: String
            if calendar.isDateInToday(date) {
                key = "Today"
            } else if calendar.isDateInYesterday(date) {
                key = "Yesterday"
            } else if let weekAgo = calendar.date(byAdding: .day, value: -7, to: .now), date > weekAgo {
                key = "This week"
            } else {
                key = "Earlier"
            }
            buckets[key, default: []].append(session)
        }
        return ["Today", "Yesterday", "This week", "Earlier"].compactMap { key in
            guard let group = buckets[key], !group.isEmpty else { return nil }
            return (title: key, sessions: group)
        }
    }
}

import SwiftUI

// Stores for the CRM + templates screens. Each is @MainActor @Observable, loads
// via async APIClient methods, keeps stale data during reloads, and exposes a
// single first-load flag so views can show SkeletonRows only on the first pass.

// MARK: - Deals

@MainActor
@Observable
final class CRMDealsStore {
    private(set) var pipelines: [CRMPipeline] = []
    private(set) var deals: [CRMDeal] = []
    private(set) var summary: CRMDealsSummary?
    private(set) var totalCount: Int?
    /// More deals match than the 200 loaded; the summary still counts them all.
    private(set) var hasMore = false
    /// Which CRM the workspace runs on; nil until read.
    private(set) var settings: CRMSettingsSummary?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false

    /// nil = all pipelines; otherwise the selected pipeline id.
    var pipelineID: String?
    /// nil = every status; otherwise "open" | "won" | "lost".
    var statusFilter: String?
    var query = ""

    private var generation = 0

    var selectedPipeline: CRMPipeline? {
        guard let pipelineID else { return nil }
        return pipelines.first { $0.id == pipelineID }
    }

    /// Stages of the active pipeline, ordered, for grouping the list.
    var orderedStages: [CRMStage] {
        selectedPipeline?.orderedStages ?? []
    }

    func stage(_ id: String?) -> CRMStage? {
        guard let id else { return nil }
        for pipeline in pipelines {
            if let match = pipeline.stages?.first(where: { $0.id == id }) { return match }
        }
        return nil
    }

    /// Currency shown in the stat strip: summary's, else the first deal's.
    var displayCurrency: String? {
        summary?.currency ?? deals.first?.currency
    }

    /// Drawer scope count for a status filter (nil = all). The summary is
    /// requested without the status filter so these stay stable across scopes.
    func statusCount(_ status: String?) -> Int? {
        guard let summary else { return nil }
        switch status {
        case "open": return summary.openCount
        case "won": return summary.wonCount
        case "lost": return summary.lostCount
        default: return summary.total
        }
    }

    /// Open deals in a pipeline, summed from the stage counts when present.
    func pipelineDealCount(_ pipeline: CRMPipeline) -> Int? {
        let counts = (pipeline.stages ?? []).compactMap(\.dealCount)
        guard !counts.isEmpty else { return nil }
        return counts.reduce(0, +)
    }

    /// The board's pipeline, status and search as a filter for the full list past the first 200.
    var recordsFilter: WorkspaceDocument {
        var filter: WorkspaceDocument = ["sort_by": .string("created_at")]
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { filter["query"] = .string(trimmed) }
        if let statusFilter { filter["statuses"] = .strings([statusFilter]) }
        if let pipelineID { filter["pipeline_ids"] = .strings([pipelineID]) }
        return filter
    }

    private func searchBody() -> CRMDealSearchBody {
        var body = CRMDealSearchBody()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { body.query = trimmed }
        if let statusFilter { body.statuses = [statusFilter] }
        if let pipelineID { body.pipelineIDs = [pipelineID] }
        body.sortBy = "created_at"
        return body
    }

    func load(_ api: APIClient) async {
        generation += 1
        let gen = generation
        isLoading = true
        if !hasLoaded { errorMessage = nil }
        do {
            // Pipelines are a bare array; fetch them first so grouping works.
            let pipes: [CRMPipeline] = try await api.get("crm/pipelines")
            guard gen == generation else { return }
            let ordered = pipes.sorted { ($0.position ?? 0) < ($1.position ?? 0) }
            // Default to the first pipeline if nothing valid is selected.
            if pipelineID == nil || !ordered.contains(where: { $0.id == pipelineID }) {
                pipelineID = ordered.first?.id
            }

            let body = searchBody()
            // Summary without status/query so drawer scope counts stay stable
            // while a scope or search is active (pipeline-scoped only).
            var unfiltered = body
            unfiltered.statuses = nil
            unfiltered.query = nil
            let summaryBody = unfiltered
            async let dealsPage: CRMPage<CRMDeal> = api.post("crm/deals/search", body: body, query: ["limit": "200"])
            async let summaryResult: CRMDealsSummary = api.post("crm/deals/summary", body: summaryBody)
            async let settingsResult: CRMSettingsSummary = api.get("crm/settings")
            let page = try await dealsPage
            let summaryValue = try? await summaryResult
            let settingsValue = try? await settingsResult
            guard gen == generation else { return }

            withAnimation(.snappy) {
                pipelines = ordered
                deals = page.items
                totalCount = (page.pagination?.total).map(Int.init)
                hasMore = page.pagination?.hasMore == true
                summary = summaryValue
                if let settingsValue { settings = settingsValue }
            }
            errorMessage = nil
            hasLoaded = true
            isLoading = false
        } catch {
            guard gen == generation else { return }
            if !hasLoaded { errorMessage = error.localizedDescription }
            isLoading = false
        }
    }

    /// Whether this deal's provider closes deals by stage (HubSpot), so status and stage move together.
    func stagesClose(_ deal: CRMDeal) -> Bool {
        CRMProviderName.wonLostAreStages(settings?.provider) && stages(of: deal).contains { $0.closed == true }
    }

    func stages(of deal: CRMDeal) -> [CRMStage] {
        let id = deal.pipelineID ?? pipelineID
        return pipelines.first { $0.id == id }?.orderedStages ?? []
    }

    /// The change that sets a status: on HubSpot also the closed stage that means it.
    func statusBody(for deal: CRMDeal, status: String) -> CRMDealUpdateBody {
        var body = CRMDealUpdateBody()
        body.status = status
        guard stagesClose(deal) else { return body }
        let stages = self.stages(of: deal)
        let target: CRMStage? = switch status {
        case "won": stages.first { $0.closed == true && $0.won == true }
        case "lost": stages.first { $0.closed == true && $0.won != true }
        default: stages.first(where: { $0.id == deal.stageID && $0.closed != true }) ?? stages.first { $0.closed != true }
        }
        if let target, target.id != deal.stageID { body.stageID = target.id }
        return body
    }

    /// The change that moves a stage: on HubSpot a closed stage also decides won or lost.
    func stageBody(for deal: CRMDeal, stageID: String) -> CRMDealUpdateBody {
        var body = CRMDealUpdateBody()
        if stageID != deal.stageID { body.stageID = stageID }
        guard stagesClose(deal), let stage = stages(of: deal).first(where: { $0.id == stageID }) else { return body }
        let status = stage.closed == true ? (stage.won == true ? "won" : "lost") : "open"
        if status != (deal.status ?? "open") { body.status = status }
        return body
    }

    /// Deals in a stage (open only; won/lost drop out of stage columns).
    func deals(inStage stageID: String) -> [CRMDeal] {
        deals.filter { $0.stageID == stageID && ($0.status ?? "open") == "open" }
    }

    var closedDeals: [CRMDeal] {
        deals.filter { ($0.status ?? "open") != "open" }
    }

    /// With `checked`, rereads the deal and refuses if a teammate saved since; the API is last-write-wins, so this is what keeps their change.
    func update(_ api: APIClient, deal: CRMDeal, body: CRMDealUpdateBody, checked: Bool = false) async throws {
        if checked {
            let fresh: CRMDeal = try await api.get("crm/deals/\(deal.id)")
            guard fresh.updatedAt == deal.updatedAt else {
                throw WorkspaceIssue("A teammate changed this deal while you were editing. Close it to see their version, then make your change again.")
            }
        }
        let updated: CRMDeal = try await api.patch("crm/deals/\(deal.id)", body: body)
        withAnimation(.snappy) {
            if let index = deals.firstIndex(where: { $0.id == deal.id }) {
                // Preserve joined fields the PATCH response may omit.
                var merged = updated
                if merged.contact == nil { merged.contact = deals[index].contact }
                if merged.stage == nil { merged.stage = stage(updated.stageID) }
                deals[index] = merged
            }
        }
    }
}

// MARK: - Tasks

/// Drawer scopes for the tasks browser. All are client-side slices of the
/// loaded page; the search endpoint has no due-date bucket filters.
enum CRMTaskScope: String, CaseIterable, Identifiable {
    case open, dueToday, overdue, upcoming, completed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .open: "Open"
        case .dueToday: "Due today"
        case .overdue: "Overdue"
        case .upcoming: "Upcoming"
        case .completed: "Completed"
        }
    }

    var icon: String {
        switch self {
        case .open: "tray.full.fill"
        case .dueToday: "sun.max.fill"
        case .overdue: "exclamationmark.circle.fill"
        case .upcoming: "calendar"
        case .completed: "checkmark.circle.fill"
        }
    }
}

@MainActor
@Observable
final class CRMTasksStore {
    private(set) var tasks: [CRMTask] = []
    /// More tasks match than the 200 loaded; the summary still counts them all.
    private(set) var hasMore = false
    private(set) var types: [CRMTaskType] = []
    private(set) var summary: CRMTasksSummary?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false

    var query = ""
    var scope: CRMTaskScope = .open

    private var generation = 0

    /// The board's scope and search as a filter for the full list past the first 200.
    var recordsFilter: WorkspaceDocument {
        var filter: WorkspaceDocument = ["sort_by": .string("due_date"), "reverse": .bool(true)]
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { filter["query"] = .string(trimmed) }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        switch scope {
        case .open: filter["statuses"] = .strings(["pending", "in_progress"])
        case .overdue: filter["overdue"] = .bool(true)
        case .completed: filter["statuses"] = .strings(["completed", "cancelled"])
        case .dueToday:
            filter["statuses"] = .strings(["pending", "in_progress"])
            filter["due_after"] = .string(today.ISO8601Format())
            filter["due_before"] = .string(tomorrow.addingTimeInterval(-1).ISO8601Format())
        case .upcoming:
            filter["statuses"] = .strings(["pending", "in_progress"])
            filter["due_after"] = .string(tomorrow.ISO8601Format())
        }
        return filter
    }

    private func searchBody() -> CRMTaskSearchBody {
        var body = CRMTaskSearchBody()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { body.query = trimmed }
        body.sortBy = "due_date"
        body.reverse = true
        return body
    }

    // Section buckets. Overdue floats first, then open (not done, not overdue),
    // then completed/cancelled.
    var overdue: [CRMTask] {
        tasks.filter { $0.isOverdue }
    }

    var open: [CRMTask] {
        tasks.filter { !$0.isDone && !$0.isOverdue }
    }

    var done: [CRMTask] {
        tasks.filter { $0.isDone }
    }

    /// Everything not completed/cancelled, overdue included (the Open scope).
    var notDone: [CRMTask] {
        tasks.filter { !$0.isDone }
    }

    /// Tasks in a drawer scope, sliced client-side from the loaded page.
    func tasks(in scope: CRMTaskScope) -> [CRMTask] {
        let calendar = Calendar.current
        switch scope {
        case .open:
            return notDone
        case .dueToday:
            return notDone.filter { $0.dueDate.map(calendar.isDateInToday) ?? false }
        case .overdue:
            return overdue
        case .upcoming:
            return notDone.filter { task in
                guard let due = task.dueDate else { return false }
                return due > Date() && !calendar.isDateInToday(due)
            }
        case .completed:
            return done
        }
    }

    /// Scope counts for the drawer. Open/overdue/completed prefer the server
    /// summary; due today and upcoming are derived from the loaded page
    /// (limit 200), so they can undercount very large task lists.
    func count(for scope: CRMTaskScope) -> Int {
        switch scope {
        case .open:
            return summary?.openCount ?? notDone.count
        case .overdue:
            return summary?.overdueCount ?? overdue.count
        case .completed:
            if let summary { return (summary.completedCount ?? 0) + (summary.cancelledCount ?? 0) }
            return done.count
        case .dueToday, .upcoming:
            return tasks(in: scope).count
        }
    }

    func load(_ api: APIClient) async {
        generation += 1
        let gen = generation
        isLoading = true
        if !hasLoaded { errorMessage = nil }
        do {
            let body = searchBody()
            async let tasksPage: CRMPage<CRMTask> = api.post("crm/tasks/search", body: body, query: ["limit": "200"])
            async let summaryResult: CRMTasksSummary = api.post("crm/tasks/summary", body: body)
            // Task types wrap in {"data":[...]}; tolerate failure (feature seeds on first list).
            async let typesResult: CRMPage<CRMTaskType> = api.get("crm/task-types")

            let page = try await tasksPage
            let summaryValue = try? await summaryResult
            let typesValue = try? await typesResult
            guard gen == generation else { return }

            withAnimation(.snappy) {
                tasks = page.items
                hasMore = page.pagination?.hasMore == true
                summary = summaryValue
                if let typesValue { types = typesValue.items.sorted { ($0.position ?? 0) < ($1.position ?? 0) } }
            }
            errorMessage = nil
            hasLoaded = true
            isLoading = false
        } catch {
            guard gen == generation else { return }
            if !hasLoaded { errorMessage = error.localizedDescription }
            isLoading = false
        }
    }

    func create(_ api: APIClient, body: CRMTaskCreateBody) async throws {
        let task: CRMTask = try await api.post("crm/tasks", body: body, idempotent: true)
        withAnimation(.snappy) {
            tasks.insert(task, at: 0)
        }
    }

    /// Flip completion. Completed <-> pending; setting completed stamps completed_at server-side.
    func setDone(_ api: APIClient, task: CRMTask, done: Bool) async throws {
        // Optimistic: flip it now, put it back if the server refuses.
        var local = task
        local.status = done ? "completed" : "pending"
        local.completedAt = done ? .now : nil
        replace(local)
        var body = CRMTaskUpdateBody()
        body.status = local.status
        do {
            let updated: CRMTask = try await api.patch("crm/tasks/\(task.id)", body: body)
            replace(updated)
        } catch {
            replace(task)
            throw error
        }
    }

    /// Tasks finished today, for the today ring.
    var doneToday: Int {
        tasks.count { $0.isDone && ($0.completedAt.map(Calendar.current.isDateInToday) ?? false) }
    }

    private func replace(_ task: CRMTask) {
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
            if let index = tasks.firstIndex(where: { $0.id == task.id }) {
                tasks[index] = task
            }
        }
    }
}

// MARK: - Meetings

/// Drawer scopes for the meetings browser. Today is a client-side slice of the
/// upcoming timeframe (the API only knows upcoming/past).
enum CRMMeetingScope: String, CaseIterable, Identifiable {
    case upcoming, today, past, all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .upcoming: "Upcoming"
        case .today: "Today"
        case .past: "Past"
        case .all: "All"
        }
    }

    var icon: String {
        switch self {
        case .upcoming: "calendar.badge.clock"
        case .today: "sun.max.fill"
        case .past: "clock.arrow.circlepath"
        case .all: "calendar"
        }
    }

    /// API `timeframe` query value backing this scope; empty asks for every meeting.
    var timeframe: String {
        switch self {
        case .past: "past"
        case .all: ""
        default: "upcoming"
        }
    }
}

@MainActor
@Observable
final class CRMMeetingsStore {
    private(set) var meetings: [CRMMeeting] = []
    private(set) var summary: CRMMeetingsSummary?
    private(set) var totalCount: Int?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false

    var query = ""
    var scope: CRMMeetingScope = .upcoming
    /// "upcoming" | "past" — derived from the scope.
    var timeframe: String { scope.timeframe }

    /// Meetings for the active scope; Today filters the upcoming load.
    var visibleMeetings: [CRMMeeting] {
        scope == .today ? meetings.filter(\.isToday) : meetings
    }

    /// Drawer scope counts from the server summary (past has none).
    func count(for scope: CRMMeetingScope) -> Int? {
        switch scope {
        case .upcoming: summary?.upcoming
        case .today: summary?.today
        case .past: nil
        case .all: summary?.total
        }
    }

    /// Soonest non-canceled meeting from an upcoming load, for the hero badge.
    var nextUpcoming: CRMMeeting? {
        guard scope == .upcoming || scope == .today else { return nil }
        return meetings.first { $0.status != "canceled" && ($0.scheduledFor ?? .distantPast) >= Date() }
    }

    /// nil = every status; otherwise booked | rescheduled | canceled | completed | no_show (server-side).
    var status: String?
    private(set) var nextCursor: String?
    private(set) var isLoadingMore = false
    private(set) var loadMoreError: String?

    private var generation = 0

    private func params(cursor: String?) -> [String: String?] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        var params: [String: String?] = ["limit": "100"]
        if !timeframe.isEmpty { params["timeframe"] = timeframe }
        if !trimmed.isEmpty { params["q"] = trimmed }
        if let status { params["status"] = status }
        if let cursor { params["cursor"] = cursor }
        return params
    }

    func load(_ api: APIClient) async {
        generation += 1
        let gen = generation
        isLoading = true
        if !hasLoaded { errorMessage = nil }
        do {
            // async let captures concurrently; give it an immutable copy.
            let filters = params(cursor: nil)
            async let listPage: CRMPage<CRMMeeting> = api.get("meetings", query: filters)
            async let summaryResult: CRMMeetingsSummary = api.get("meetings/summary")
            let page = try await listPage
            let summaryValue = try? await summaryResult
            guard gen == generation else { return }

            withAnimation(.snappy) {
                meetings = sortedForTimeframe(page.items)
                totalCount = (page.pagination?.total).map(Int.init)
                summary = summaryValue
            }
            nextCursor = page.pagination?.hasMore == true ? page.pagination?.nextCursor : nil
            loadMoreError = nil
            errorMessage = nil
            hasLoaded = true
            isLoading = false
        } catch {
            guard gen == generation else { return }
            if !hasLoaded { errorMessage = error.localizedDescription }
            isLoading = false
        }
    }

    /// The next page of the same filters, appended; a reload started meanwhile wins.
    func loadMore(_ api: APIClient) async {
        guard let cursor = nextCursor, !isLoadingMore else { return }
        let gen = generation
        isLoadingMore = true
        defer { if gen == generation { isLoadingMore = false } }
        do {
            let page: CRMPage<CRMMeeting> = try await api.get("meetings", query: params(cursor: cursor))
            guard gen == generation else { return }
            let known = Set(meetings.map(\.id))
            meetings = sortedForTimeframe(meetings + page.items.filter { !known.contains($0.id) })
            nextCursor = page.pagination?.hasMore == true ? page.pagination?.nextCursor : nil
            loadMoreError = nil
        } catch {
            guard gen == generation else { return }
            loadMoreError = error.localizedDescription
        }
    }

    /// A meeting logged by hand, at its place in the agenda when it belongs to this timeframe.
    func insert(_ meeting: CRMMeeting) {
        let upcoming = (meeting.scheduledFor ?? .distantPast) >= Date()
        guard scope == .all || (scope == .past ? !upcoming : upcoming), status == nil || status == meeting.status else { return }
        withAnimation(.snappy) {
            meetings = sortedForTimeframe(meetings.filter { $0.id != meeting.id } + [meeting])
            totalCount = totalCount.map { $0 + 1 }
        }
    }

    // Upcoming sorts soonest-first; past shows most recent first.
    private func sortedForTimeframe(_ items: [CRMMeeting]) -> [CRMMeeting] {
        items.sorted { lhs, rhs in
            let l = lhs.scheduledFor ?? .distantPast
            let r = rhs.scheduledFor ?? .distantPast
            return timeframe == "upcoming" ? l < r : l > r
        }
    }

    /// `DELETE /meetings/:id` removes the record from Warmbly; it cancels nothing at Calendly or Cal.com.
    func delete(_ api: APIClient, meeting: CRMMeeting) async throws {
        let _: CRMDeletedResponse = try await api.delete("meetings/\(meeting.id)")
        remove(meeting.id)
    }

    func remove(_ id: String) {
        guard meetings.contains(where: { $0.id == id }) else { return }
        withAnimation(.snappy) {
            meetings.removeAll { $0.id == id }
            if let total = totalCount, total > 0 { totalCount = total - 1 }
        }
    }
}

// MARK: - Templates

@MainActor
@Observable
final class TemplatesStore {
    private(set) var templates: [EmailTemplate] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false

    var query = ""

    private var generation = 0

    func load(_ api: APIClient) async {
        generation += 1
        let gen = generation
        isLoading = true
        if !hasLoaded { errorMessage = nil }
        do {
            var mutableParams: [String: String?] = [:]
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { mutableParams["q"] = trimmed }
            let params = mutableParams
            let page: CRMPage<EmailTemplate> = try await api.get("templates", query: params)
            guard gen == generation else { return }
            withAnimation(.snappy) {
                templates = page.items.sorted { ($0.position ?? 0) < ($1.position ?? 0) }
            }
            errorMessage = nil
            hasLoaded = true
            isLoading = false
        } catch {
            guard gen == generation else { return }
            if !hasLoaded { errorMessage = error.localizedDescription }
            isLoading = false
        }
    }

    @discardableResult
    func duplicate(_ api: APIClient, template: EmailTemplate) async throws -> EmailTemplate {
        let copy: EmailTemplate = try await api.post("templates/\(template.id)/duplicate")
        upsert(copy)
        return copy
    }

    func delete(_ api: APIClient, template: EmailTemplate) async throws {
        try await api.change(.delete, "templates/\(template.id)")
        remove(template.id)
    }

    /// The order the member set, applied once the server took it.
    func reorder(_ api: APIClient, ids: [String]) async throws {
        try await api.change(.patch, "templates/reorder", ["ids": .strings(ids)])
        let byID = Dictionary(templates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        withAnimation(.snappy) {
            templates = ids.enumerated().compactMap { index, id in
                guard var template = byID[id] else { return nil }
                template.position = index + 1
                return template
            } + templates.filter { !ids.contains($0.id) }
        }
    }

    /// A saved or copied template, in place or at its position; a search hides what it does not match.
    func upsert(_ template: EmailTemplate) {
        withAnimation(.snappy) {
            if let index = templates.firstIndex(where: { $0.id == template.id }) {
                templates[index] = template
            } else {
                templates.append(template)
            }
            templates.sort { ($0.position ?? 0) < ($1.position ?? 0) }
        }
    }

    func remove(_ id: String) {
        withAnimation(.snappy) { templates.removeAll { $0.id == id } }
    }
}

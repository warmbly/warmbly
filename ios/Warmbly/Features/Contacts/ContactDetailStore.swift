import SwiftUI

/// Who may read what on a contact's detail. Restricted members reach no `/contacts` route.
enum ContactAccess {
    /// `GET /contacts/:id` and its emails, timeline, notes and deals: View contacts.
    @MainActor
    static func canView(_ session: SessionStore) -> Bool {
        !session.restricted && session.can(.viewContacts)
    }

    /// `GET /contacts/:id/emails/:task_id` takes View contacts and Access Unibox.
    @MainActor
    static func canReadSentCopy(_ session: SessionStore) -> Bool {
        canView(session) && session.can(.accessUnibox)
    }

    /// Why a sent copy can or cannot open here; the server stays the authority while the plan is unknown or stale.
    enum SentCopyGate: Equatable {
        case open, permission, plan

        var refusal: String? {
            switch self {
            case .open: nil
            case .permission: "Viewing a sent email takes the View contacts and Access Unibox permissions."
            case .plan: "This workspace's plan doesn't include the inbox, so sent emails can't be opened here."
            }
        }
    }

    @MainActor
    static func sentCopyGate(_ session: SessionStore, _ status: WorkspaceStatusStore?) -> SentCopyGate {
        guard canReadSentCopy(session) else { return .permission }
        if let status, !status.stale, status.planFeatures(session)?.canUseUnibox == false { return .plan }
        return .open
    }

    /// Everything a sent copy was read under: member, sign-in, workspace, role and scope, and server.
    @MainActor
    static func sentCopyScope(_ session: SessionStore) -> String {
        let owner = session.workspaceOwner
        return [owner?.userID ?? "", owner?.orgID ?? "", session.shellIdentity, APIClient.originKey(),
                String(session.clientPreviewSignIn)].joined(separator: "|")
    }

    /// Notes are written with Manage contacts.
    @MainActor
    static func canManage(_ session: SessionStore) -> Bool {
        !session.restricted && session.canAct(.manageContacts)
    }

    /// A refusal that will not change on retry: the contact is gone or no longer this member's to read.
    static func isDefinitive(_ error: Error) -> Bool {
        if case let APIError.server(status, _) = error { return status == 403 || status == 404 }
        return false
    }

    /// The request was abandoned (the screen left, or the workspace or sign-in changed under it).
    static func isAbandoned(_ error: Error) -> Bool {
        if error is CancellationError || error is RequestScopeError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        return false
    }
}

/// One paged section of the contact detail.
struct ContactFeed<Row: Sendable> {
    var rows: [Row] = []
    /// The next page's query exactly as the server described it; nil when there is none.
    var next: [String: String]?
    var loading = false
    var loadingMore = false
    var loaded = false
    /// The last reload failed; any rows shown are from before it.
    var error: String?
    /// The last next-page request failed; retried by hand rather than on appear.
    var moreError: String?
    /// The server refused this section for good, so nothing it showed before is kept.
    var unavailable = false
    /// Bumped by a reload or a local change; an answer from an older generation is dropped.
    fileprivate(set) var generation = 0

    var hasMore: Bool { next != nil }
}

struct ContactFeedPage<Row: Sendable>: Sendable {
    var rows: [Row]
    var next: [String: String]?
}

/// The contact header and its four sections; each answer lands only while its workspace, sign-in and request are still current.
@MainActor
@Observable
final class ContactDetailStore {
    let contactID: String
    private(set) var contact: Contact
    private(set) var headerLoaded = false
    /// Set when the server refused the contact itself; every section is cleared with it.
    private(set) var unavailable: String?

    private var headerGeneration = 0
    /// Bumped by every local edit, so a header read that started before it cannot undo it.
    private var localEdits = 0

    private(set) var emails = ContactFeed<ContactEmailActivity>()
    private(set) var timeline = ContactFeed<ContactTimelineEntry>()
    private(set) var notes = ContactFeed<ContactNote>()
    private(set) var deals = ContactFeed<ContactDeal>()
    /// This contact's CRM tasks, paged from `POST /crm/tasks/search` with `contact_id`.
    private(set) var tasks = ContactFeed<WorkspaceDocument>()
    /// Off: only pending and in-progress tasks. On: every status.
    private(set) var tasksIncludeDone = false
    /// The Timeline's search, group and days; memory only, and this store is bound to one member, workspace and contact.
    private(set) var timelineFilter = ContactTimelineFilter()
    /// The member stopped the automatic look further for the current filter.
    private(set) var timelineLookStopped = false
    /// Pages the read ahead fetched for this filter and timeline generation, bounded even when pages bring nothing new.
    private var timelineLookPages = 0
    private var timelineLookGeneration = -1

    init(contact: Contact) {
        self.contact = contact
        contactID = contact.id
    }

    var id: String { contactID }

    // MARK: Header

    /// GET /contacts/:id returns the ContactDetail (contact fields + engagement + suppression).
    func refreshHeader(_ env: AppEnvironment) async {
        guard ContactAccess.canView(env.session), unavailable == nil else { return }
        headerGeneration += 1
        let generation = headerGeneration
        let edits = localEdits
        guard let scope = await UniboxActionScope.current(env) else { return }
        do {
            let detail: Contact = try await scope.run { try await env.api.get("contacts/\(contactID)") }
            guard await scope.isCurrent(env), generation == headerGeneration, edits == localEdits,
                  detail.id == contactID else { return }
            withAnimation(.snappy) { contact = detail }
            headerLoaded = true
            headerIssue = nil
        } catch {
            guard !ContactAccess.isAbandoned(error), await scope.isCurrent(env), generation == headerGeneration else { return }
            if ContactAccess.isDefinitive(error) {
                markUnavailable(error)
            } else {
                // Kept on screen with a retry; never logged, since the request names a person.
                headerIssue = "Couldn't refresh this contact. What's shown may be out of date."
            }
        }
    }

    /// The last header read failed for a reason a retry can fix; the values shown are from before it.
    private(set) var headerIssue: String?

    /// A change this member just made (edit sheet, subscription toggle); wins over any read in flight.
    func applyLocal(_ updated: Contact) {
        guard updated.id == contactID else { return }
        localEdits += 1
        withAnimation(.snappy) { contact = updated }
    }

    /// The role was given back: a refusal it caused no longer stands.
    func accessRestored() {
        unavailable = nil
        headerIssue = nil
    }

    /// The member can no longer read contacts here: nothing already loaded stays on screen.
    func clearForLostAccess() {
        headerGeneration += 1
        reset(\.emails)
        reset(\.timeline)
        reset(\.notes)
        reset(\.deals)
        reset(\.tasks)
        timelineFilter = ContactTimelineFilter()
        timelineLookStopped = false
    }

    private func markUnavailable(_ error: Error) {
        var gone = false
        if case let APIError.server(status, _) = error { gone = status == 404 }
        unavailable = gone
            ? "This contact was deleted or is no longer in this workspace."
            : "You no longer have access to this contact."
        headerIssue = nil
        clearForLostAccess()
    }

    private func reset<Row>(_ path: ReferenceWritableKeyPath<ContactDetailStore, ContactFeed<Row>>) {
        var empty = ContactFeed<Row>()
        empty.generation = self[keyPath: path].generation + 1
        self[keyPath: path] = empty
    }

    // MARK: Shared page loader

    /// A reload supersedes anything in flight; a next page waits and never overlaps another request for the same section.
    private func load<Row>(
        _ path: ReferenceWritableKeyPath<ContactDetailStore, ContactFeed<Row>>,
        _ env: AppEnvironment,
        more: Bool,
        key: ((Row) -> String)? = nil,
        fetch: ([String: String]) async throws -> ContactFeedPage<Row>
    ) async {
        guard ContactAccess.canView(env.session), unavailable == nil else { return }
        var params: [String: String] = [:]
        if more {
            let feed = self[keyPath: path]
            guard !feed.loading, !feed.loadingMore, !feed.unavailable, let next = feed.next else { return }
            params = next
            self[keyPath: path].loadingMore = true
            self[keyPath: path].moreError = nil
        } else {
            self[keyPath: path].generation += 1
            self[keyPath: path].loading = true
            self[keyPath: path].loadingMore = false
        }
        let generation = self[keyPath: path].generation

        func settle() {
            guard self[keyPath: path].generation == generation else { return }
            self[keyPath: path].loading = false
            self[keyPath: path].loadingMore = false
        }

        let request = params
        guard let scope = await UniboxActionScope.current(env) else { settle(); return }
        do {
            let page = try await scope.run { try await fetch(request) }
            let current = await scope.isCurrent(env)
            guard current, self[keyPath: path].generation == generation else { settle(); return }
            withAnimation(.snappy) {
                if more {
                    let seen = key.map { key in Set(self[keyPath: path].rows.map(key)) } ?? []
                    let fresh = key.map { key in page.rows.filter { !seen.contains(key($0)) } } ?? page.rows
                    self[keyPath: path].rows.append(contentsOf: fresh)
                } else {
                    self[keyPath: path].rows = page.rows
                }
                self[keyPath: path].next = page.next
            }
            self[keyPath: path].loaded = true
            self[keyPath: path].error = nil
            self[keyPath: path].moreError = nil
            self[keyPath: path].unavailable = false
        } catch {
            let current = await scope.isCurrent(env)
            guard current, self[keyPath: path].generation == generation, !ContactAccess.isAbandoned(error) else { settle(); return }
            if ContactAccess.isDefinitive(error) {
                withAnimation(.snappy) {
                    self[keyPath: path].rows = []
                    self[keyPath: path].next = nil
                }
                self[keyPath: path].unavailable = true
                self[keyPath: path].loaded = true
                self[keyPath: path].error = error.localizedDescription
            } else if more {
                self[keyPath: path].moreError = error.localizedDescription
            } else {
                self[keyPath: path].error = error.localizedDescription
            }
        }
        settle()
    }

    // MARK: Emails (GET /contacts/:id/emails)

    /// Keyset on the last row's `(sent_at, task_id)`, which is what the handler reads back.
    func loadEmails(_ env: AppEnvironment, more: Bool = false) async {
        let id = contactID
        await load(\.emails, env, more: more, key: { $0.taskID }) { params in
            var query: [String: String?] = ["limit": "50"]
            for (name, value) in params { query[name] = value }
            let page: ListResponse<ContactEmailActivity> = try await env.api.get("contacts/\(id)/emails", query: query)
            var next: [String: String]?
            if page.pagination?.hasMore == true, let last = page.data.last, let at = last.sentAtRaw {
                next = ["before_at": at, "before_id": last.taskID]
            }
            return ContactFeedPage(rows: page.data, next: next)
        }
    }

    // MARK: Timeline (GET /contacts/:id/timeline)

    /// Pages on the opaque `pagination.next_cursor`; an older server's bare `before` is the fallback.
    func loadTimeline(_ env: AppEnvironment, more: Bool = false) async {
        let id = contactID
        await load(\.timeline, env, more: more, key: { $0.dedupeKey }) { params in
            var query: [String: String?] = ["limit": "50"]
            for (name, value) in params { query[name] = value }
            let result: ContactTimelineResult = try await env.api.get("contacts/\(id)/timeline", query: query)
            var seen = Set<String>()
            let rows = (result.data ?? []).filter { seen.insert($0.dedupeKey).inserted }
            let hasMore = result.pagination?.hasMore ?? result.hasMore ?? false
            var next: [String: String]?
            if hasMore {
                if let cursor = result.pagination?.nextCursor, !cursor.isEmpty {
                    guard cursor != params["cursor"] else { throw ContactTimelinePageError() }
                    next = ["cursor": cursor]
                } else if let before = rows.last?.atRaw, let at = ContactsWire.date(before) {
                    // The bare timestamp must move strictly older, or the next page would repeat this one.
                    if let previous = params["before"].flatMap({ ContactsWire.date($0) }), at >= previous { throw ContactTimelinePageError() }
                    next = ["before": before]
                } else {
                    throw ContactTimelinePageError()
                }
            }
            return ContactFeedPage(rows: rows, next: next)
        }
    }

    /// Changes the Timeline's filter; a new filter may look further again.
    func setTimelineFilter(_ filter: ContactTimelineFilter) {
        guard filter != timelineFilter else { return }
        timelineFilter = filter
        timelineLookStopped = false
        timelineLookPages = 0
    }

    /// One page of the bounded read ahead.
    func lookFurther(_ env: AppEnvironment) async {
        if timelineLookGeneration != timeline.generation {
            timelineLookGeneration = timeline.generation
            timelineLookPages = 0
        }
        guard timelineLookPages < Self.lookFurtherPages else { return }
        timelineLookPages += 1
        await loadTimeline(env, more: true)
    }

    func stopLookingFurther() { timelineLookStopped = true }

    /// As on the dashboard, a narrow filter reads ahead until about 15 matches or 250 loaded events, never past.
    static let lookFurtherMatches = 15
    static let lookFurtherLimit = 250
    static let lookFurtherPages = 8

    func shouldLookFurther(matches: Int) -> Bool {
        let feed = timeline
        return timelineFilter.isActive && !timelineLookStopped && unavailable == nil
            && (timelineLookGeneration != feed.generation || timelineLookPages < Self.lookFurtherPages)
            && matches < Self.lookFurtherMatches && feed.rows.count < Self.lookFurtherLimit
            && feed.hasMore && feed.loaded && !feed.loading && !feed.loadingMore
            && feed.error == nil && feed.moreError == nil && !feed.unavailable
    }

    /// Whether the automatic read ahead is what is loading now, so it can be offered a stop.
    func isLookingFurther(matches: Int) -> Bool {
        let feed = timeline
        return timelineFilter.isActive && !timelineLookStopped && feed.loadingMore
            && matches < Self.lookFurtherMatches && feed.rows.count < Self.lookFurtherLimit
    }

    // MARK: Notes (GET/POST/PATCH/DELETE /contacts/:id/notes)

    func loadNotes(_ env: AppEnvironment, more: Bool = false) async {
        let id = contactID
        await load(\.notes, env, more: more, key: { $0.id }) { params in
            var query: [String: String?] = ["limit": "50"]
            for (name, value) in params { query[name] = value }
            let page: ListResponse<ContactNote> = try await env.api.get("contacts/\(id)/notes", query: query)
            let cursor = page.pagination?.nextCursor
            let next = page.pagination?.hasMore == true && cursor?.isEmpty == false ? ["cursor": cursor ?? ""] : nil
            return ContactFeedPage(rows: page.data, next: next)
        }
    }

    func addNote(_ env: AppEnvironment, content: String) async throws {
        let id = contactID
        let scope = try await noteScope(env)
        let note: ContactNote = try await scope.run {
            try await env.api.post("contacts/\(id)/notes", body: ContactNoteBody(content: content), idempotent: true)
        }
        guard await scope.isCurrent(env) else { throw RequestScopeError.workspaceChanged }
        settleNoteChange(env) {
            notes.rows.removeAll { $0.id == note.id }
            notes.rows.insert(note, at: 0)
        }
    }

    func updateNote(_ env: AppEnvironment, noteID: String, content: String) async throws {
        let id = contactID
        let scope = try await noteScope(env)
        let note: ContactNote = try await scope.run {
            try await env.api.patch("contacts/\(id)/notes/\(noteID)", body: ContactNoteBody(content: content))
        }
        guard await scope.isCurrent(env) else { throw RequestScopeError.workspaceChanged }
        settleNoteChange(env) {
            if let index = notes.rows.firstIndex(where: { $0.id == noteID }) { notes.rows[index] = note }
        }
    }

    func deleteNote(_ env: AppEnvironment, noteID: String) async throws {
        let id = contactID
        let scope = try await noteScope(env)
        let _: EmptyBody = try await scope.run { try await env.api.delete("contacts/\(id)/notes/\(noteID)") }
        guard await scope.isCurrent(env) else { throw RequestScopeError.workspaceChanged }
        settleNoteChange(env) { notes.rows.removeAll { $0.id == noteID } }
    }

    private func noteScope(_ env: AppEnvironment) async throws -> UniboxActionScope {
        guard ContactAccess.canManage(env.session), unavailable == nil else {
            throw WorkspaceIssue("You can no longer change notes on this contact.")
        }
        guard let scope = await UniboxActionScope.current(env) else { throw RequestScopeError.workspaceChanged }
        return scope
    }

    /// A read that started before this change may not include it, so it is dropped and asked again.
    private func settleNoteChange(_ env: AppEnvironment, _ change: () -> Void) {
        let interrupted = notes.loading || notes.loadingMore
        notes.generation += 1
        notes.loading = false
        notes.loadingMore = false
        withAnimation(.snappy) { change() }
        if interrupted { Task { await loadNotes(env) } }
    }

    // MARK: Social profiles (PATCH /contacts/:id with only `social.<channel>`)

    /// Sets (`write`) or clears (nil) one channel, only if it still holds what the member saw; returns the contact as stored.
    func writeSocial(_ env: AppEnvironment, channel: String, seen: ContactSocialIdentity?, write: ContactSocialWrite?) async throws -> Contact {
        guard ContactSocialChannel.named(channel).editable else {
            throw WorkspaceIssue(String(localized: "This app can't change that channel yet."))
        }
        let scope = try await socialScope(env)
        let id = contactID
        let current: Contact = try await scope.run { try await env.api.get("contacts/\(id)") }
        guard await scope.isCurrent(env), current.id == id else { throw RequestScopeError.workspaceChanged }
        guard ContactSocialIdentity.sameWrite(current.social?[channel], seen) else {
            applyLocal(current)
            throw ContactSocialConflict()
        }
        // The role or a reseller pause may have changed during the read.
        guard ContactAccess.canManage(env.session), unavailable == nil else {
            throw WorkspaceIssue(String(localized: "You can no longer change this contact's profiles."))
        }
        let body = ContactUpdateBody(social: [channel: write])
        let patched: Contact = try await scope.run { try await env.api.patch("contacts/\(id)", body: body) }
        guard await scope.isCurrent(env) else { throw RequestScopeError.workspaceChanged }
        // Read back the canonical handle and consent timestamp; the full detail also keeps engagement on screen.
        if let fresh: Contact = try? await scope.run({ try await env.api.get("contacts/\(id)") }),
           await scope.isCurrent(env), fresh.id == id {
            applyLocal(fresh)
        } else {
            var merged = current
            merged.updatedAt = patched.updatedAt ?? merged.updatedAt
            merged.social = patched.social ?? {
                var social = current.social ?? [:]
                social[channel] = write.map { ContactSocialIdentity(handle: $0.handle, consentBasis: $0.consentBasis) }
                return social
            }()
            applyLocal(merged)
        }
        return contact
    }

    private func socialScope(_ env: AppEnvironment) async throws -> UniboxActionScope {
        guard ContactAccess.canManage(env.session), unavailable == nil else {
            throw WorkspaceIssue(String(localized: "You can no longer change this contact's profiles."))
        }
        guard let scope = await UniboxActionScope.current(env) else { throw RequestScopeError.workspaceChanged }
        return scope
    }

    // MARK: Deals (GET /contacts/:id/deals, every deal on the contact as one bare array)

    func loadDeals(_ env: AppEnvironment) async {
        let id = contactID
        await load(\.deals, env, more: false) { _ in
            let rows: [ContactDeal] = try await env.api.get("contacts/\(id)/deals")
            return ContactFeedPage(rows: rows.filter { $0.contactID == nil || $0.contactID == id }, next: nil)
        }
    }

    // MARK: Tasks (POST /crm/tasks/search filtered server-side by contact_id, paged on its cursor)

    func loadTasks(_ env: AppEnvironment, more: Bool = false) async {
        let id = contactID
        let includeDone = tasksIncludeDone
        await load(\.tasks, env, more: more, key: { $0.recordID }) { params in
            var search: WorkspaceDocument = ["contact_id": .string(id), "sort_by": .string("due_date"), "reverse": .bool(true)]
            if !includeDone { search["statuses"] = .strings(["pending", "in_progress"]) }
            let query = WorkspaceQuery("crm/tasks/search", query: ["limit": "50"], search: search)
            let page = try await query.fetch(env.api, cursor: params["cursor"])
            if page.incomplete { throw WorkspaceQuery.incompletePage }
            // The filter is the server's; a row naming another contact is never shown here.
            let rows = page.rows.filter { $0.text("contact_id") == id }
            return ContactFeedPage(rows: rows, next: page.next.isEmpty ? nil : ["cursor": page.next])
        }
    }

    /// Switches between open tasks and every task, reading the list again from its first page.
    func showDoneTasks(_ on: Bool, _ env: AppEnvironment) async {
        guard on != tasksIncludeDone else { return }
        tasksIncludeDone = on
        reset(\.tasks)
        await loadTasks(env)
    }

    /// Completes or reopens one of this contact's tasks, then reads the list back.
    func setTaskStatus(_ env: AppEnvironment, task: WorkspaceDocument, status: String) async throws {
        guard ContactAccess.canManage(env.session), unavailable == nil else {
            throw WorkspaceIssue(String(localized: "You can no longer change tasks on this contact."))
        }
        guard task.text("contact_id") == contactID, !task.recordID.isEmpty else {
            throw WorkspaceIssue(String(localized: "That task is no longer linked to this contact."))
        }
        guard let scope = await UniboxActionScope.current(env) else { throw RequestScopeError.workspaceChanged }
        let path = "crm/tasks/\(task.recordID)"
        _ = try await scope.run { try await env.api.change(.patch, path, ["status": .string(status)]) }
        guard await scope.isCurrent(env) else { throw RequestScopeError.workspaceChanged }
        // Teammates refetch tasks only in the workspace the write landed in, for the contact it named.
        if task.text("contact_id") == contactID, env.session.workspaceOwner == scope.owner {
            LiveSignal.send(env, LiveCRMPatch.tasks, LiveCRMPatch.taskChange, orgID: scope.owner.orgID)
        }
        await loadTasks(env)
    }
}

/// The channel changed since the member opened it; the screen now shows the stored value.
struct ContactSocialConflict: LocalizedError {
    var errorDescription: String? {
        String(localized: "Someone changed this profile while you were editing. The current value is shown; review it and save again.")
    }
}

// MARK: - Section enum

enum ContactDetailTab: String, CaseIterable, Identifiable {
    case emails, timeline, notes, deals

    var id: String { rawValue }

    var title: String {
        switch self {
        case .emails: return "Emails"
        case .timeline: return "Timeline"
        case .notes: return "Notes"
        case .deals: return "Deals"
        }
    }
}

/// A Timeline page said there was more but gave no position that moves past it; never read as the end.
struct ContactTimelinePageError: LocalizedError {
    var errorDescription: String? {
        String(localized: "The next part of this timeline couldn't be found. Try again in a moment.")
    }
}

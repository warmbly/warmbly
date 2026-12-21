import SwiftUI

/// Names for saved ids of one source, read for one member, workspace, access and sign-in.
@MainActor @Observable
final class WorkspaceNameBook {
    enum Entry: Equatable {
        case named(String, detail: String)
        case removed, hidden, failed
    }

    struct Scope: Equatable {
        let userID: String?
        let orgID: String?
        let access: String
        let source: WorkspaceSource

        @MainActor init(_ session: SessionStore, _ source: WorkspaceSource) {
            userID = session.user?.id
            orgID = session.currentOrgID
            access = session.shellIdentity
            self.source = source
        }
    }

    private(set) var entries: [String: Entry] = [:]
    private(set) var scope: Scope?
    private var running = 0
    /// Bumped on every scope change, so an answer read for an earlier one is dropped even after switching back.
    @ObservationIgnored private var epoch = 0

    var resolving: Bool { running > 0 }

    /// Starts over when the member, workspace, access or source changed.
    func enter(_ scope: Scope) {
        guard scope != self.scope else { return }
        self.scope = scope
        entries = [:]
        epoch += 1
        running = 0
    }

    func name(_ id: String) -> String? {
        if case .named(let name, _) = entries[id] { return name }
        return nil
    }

    /// Whether a lookup has answered for `id` in this scope, named or not.
    func checked(_ id: String) -> Bool { entries[id] != nil && entries[id] != .failed }

    /// The name, or an honest line for why there is none.
    func title(_ id: String) -> String {
        switch entries[id] {
        case .named(let name, _): name
        case .removed: WorkspaceSource.removed
        case .hidden: WorkspaceSource.hidden
        case .failed: WorkspaceSource.unreadable
        case nil: resolving ? "Loading name…" : WorkspaceSource.unnamed
        }
    }

    /// A line that tells this item apart: its address or domain, else a short id.
    func detail(_ id: String) -> String {
        if case .named(_, let detail) = entries[id], !detail.isEmpty { return detail }
        return WorkspaceSource.shortID(id)
    }

    /// Records names from rows read for `scope`.
    func note(_ rows: [WorkspaceDocument], in scope: Scope) {
        enter(scope)
        for row in rows {
            let id = row.text(scope.source.id)
            guard !id.isEmpty else { continue }
            let entry = Entry.named(scope.source.name(row), detail: scope.source.detail(row))
            if entries[id] != entry { entries[id] = entry }
        }
    }

    /// Names unanswered `ids` from list pages, then by id, keeping nothing if sign-in, owner, access or source moved.
    func resolve(_ ids: [String], source: WorkspaceSource, readList: Bool, lookups: Int = WorkspaceNameBook.batch,
                 session: SessionStore, api: APIClient) async {
        let scope = Scope(session, source)
        enter(scope)
        var seenIDs = Set<String>()
        // Never asked first, then the ones whose last read failed.
        let unique = ids.filter { !$0.isEmpty && seenIDs.insert($0).inserted && !checked($0) }
        var missing = unique.filter { entries[$0] == nil } + unique.filter { entries[$0] == .failed }
        guard !missing.isEmpty else { return }
        let epoch = epoch
        running += 1
        defer { if epoch == self.epoch { running -= 1 } }
        let identity = await api.identity
        let owner = session.workspaceOwner
        func live() -> Bool {
            !Task.isCancelled && epoch == self.epoch && Scope(session, source) == scope && session.workspaceOwner == owner
        }
        guard live() else { return }
        var found: [String: Entry] = [:]
        func take(_ rows: [WorkspaceDocument]) {
            let wanted = Set(missing)
            for row in rows where wanted.contains(row.text(source.id)) {
                found[row.text(source.id)] = .named(source.name(row), detail: source.detail(row))
            }
            missing.removeAll { found[$0] != nil }
        }

        if readList {
            do {
                var page = try await Self.bound(identity, owner) { try await source.query.fetch(api) }
                var cursors: Set<String> = []
                var pages = 1
                while true {
                    take(page.rows)
                    if missing.isEmpty { break }
                    if page.next.isEmpty {
                        // Read to its end, so what is not in it no longer exists; a page that hid the rest proves nothing.
                        if !page.incomplete { for id in missing { found[id] = .removed }; missing = [] }
                        break
                    }
                    // Bounded, and never around a cycle, so a large list is not walked end to end for a label.
                    guard source.lookup == nil, pages < Self.pagedPages, cursors.insert(page.next).inserted else { break }
                    guard live() else { return }
                    let cursor = page.next
                    page = try await Self.bound(identity, owner) { try await source.query.fetch(api, cursor: cursor) }
                    pages += 1
                }
            } catch {
                guard let entry = Self.entry(for: error) else { return }
                if source.lookup == nil { for id in missing { found[id] = entry } }
            }
        }

        if let lookup = source.lookup {
            for id in missing.prefix(lookups) where Self.lookable(id) {
                guard live() else { return }
                do {
                    let row: WorkspaceValue = try await Self.bound(identity, owner) { try await api.get(lookup + "/" + id) }
                    found[id] = .named(source.name(row.record), detail: source.detail(row.record))
                } catch {
                    guard let entry = Self.entry(for: error) else { return }
                    found[id] = entry
                }
            }
        }

        let now = await api.identity
        guard live(), now == identity else { return }
        for (id, entry) in found where !checked(id) { entries[id] = entry }
    }

    /// What a failed read says about an id, or nil when the answer no longer counts (cancelled, signed out, moved on).
    private static func entry(for error: Error) -> Entry? {
        if error is CancellationError || error is RequestScopeError { return nil }
        guard let failure = error as? APIError else { return .failed }
        switch failure {
        case .unauthorized: return nil
        case .server(let status, _) where status == 404: return .removed
        case .server(let status, _) where status == 403: return .hidden
        default: return .failed
        }
    }

    private static func lookable(_ id: String) -> Bool {
        !id.isEmpty && id.rangeOfCharacter(from: CharacterSet(charactersIn: "/?#%")) == nil
    }

    private static func bound<T: Sendable>(_ identity: Int, _ owner: WorkspaceOwner?,
                                           _ read: () async throws -> T) async throws -> T {
        try await WorkspaceContext.$identity.withValue(identity) {
            guard let owner else { return try await read() }
            return try await WorkspaceContext.$owner.withValue(owner) { try await read() }
        }
    }

    static let batch = 25
    private static let pagedPages = 10
}

extension WorkspaceSource {
    /// Labels for a saved id with no name to show.
    static let unnamed = "Name not loaded"
    static let unreadable = "Couldn't load the name"

    static func shortID(_ id: String) -> String {
        id.count > 12 ? "ID \(id.prefix(8))…" : "ID \(id)"
    }

    /// A line that tells two items with the same name apart.
    func detail(_ item: WorkspaceDocument) -> String {
        let label = name(item)
        let nestedEmail = nested.map { item.object($0).text("email") } ?? ""
        for candidate in [item.text("email"), nestedEmail, item.text("domain")] where !candidate.isEmpty && candidate != label {
            return candidate
        }
        return ""
    }

    /// Labels that appear more than once, which need their detail to be told apart.
    static func repeated(_ labels: [String]) -> Set<String> {
        var seen = Set<String>(), twice = Set<String>()
        for label in labels where !seen.insert(label).inserted { twice.insert(label) }
        return twice
    }
}

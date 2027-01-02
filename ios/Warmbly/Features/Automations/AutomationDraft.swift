import SwiftUI

/// One editable automation: saved fields, undo and redo, its base server version, and a local copy that survives the app closing before Save.
@MainActor @Observable
final class AutomationDraft {
    struct Snapshot: Equatable, Sendable {
        var name: String
        var enabled: Bool
        var trigger: String
        var filter: WorkspaceDocument
        var graph: AutomationGraph

        init(_ flow: WorkspaceDocument) {
            name = flow.text("name")
            enabled = flow.flag("enabled")
            trigger = flow.text("trigger_event", "contact.created")
            filter = flow.object("filter")
            graph = AutomationGraph(flow.object("graph"))
            if !graph.hasLayout { graph.autoLayout() }
        }

        /// The write body. A filter only applies to the reply trigger, and an unknown key in it is kept.
        var body: WorkspaceDocument {
            [
                "name": .string(name.trimmedField.isEmpty ? "Automation" : name.trimmedField),
                "enabled": .bool(enabled), "trigger_event": .string(trigger),
                "filter": .object(filter), "graph": .object(graph.healed.document)
            ]
        }

        var stored: WorkspaceDocument {
            ["name": .string(name), "enabled": .bool(enabled), "trigger_event": .string(trigger),
             "filter": .object(filter), "graph": .object(graph.document)]
        }
    }

    static let draftFolder = "AutomationDrafts"
    /// The layout endpoint takes at most this many positions per request.
    private static let layoutBatch = 1000

    private(set) var id: String?
    private(set) var serverVersion = ""
    /// The private inbound webhook path the server issued, for the inbound trigger.
    private(set) var inboundURL = ""
    private(set) var current: Snapshot
    private(set) var baseline: Snapshot
    /// Bumped on every change to `current`, so a save can tell whether what it sent is still what is shown.
    private(set) var revision = 0
    /// Bumped whenever a server copy is adopted, so an older read landing late is dropped.
    private var adoption = 0
    private(set) var saving = false
    /// Steps the server already holds, the only ids the coordinate-only layout endpoint can move.
    private(set) var savedNodeIDs: Set<String> = []
    private var past: [Snapshot] = []
    private var future: [Snapshot] = []
    private var coalesceKey: String?
    private var coalesceAt = Date.distantPast
    /// A teammate's save that landed while this draft had unsaved changes.
    var remote: WorkspaceDocument?
    /// A copy kept on the device from an earlier session, offered back once.
    private(set) var recovered: Snapshot?
    private(set) var recoveredAt: Date?
    /// The server version the recovered copy was edited from differs from the one open now.
    private(set) var recoveredStale = false
    private var recoveredBase = ""

    init(flow: WorkspaceDocument) {
        let snapshot = Snapshot(flow.isEmpty ? Self.blank : flow)
        current = snapshot
        baseline = snapshot
        adopt(flow)
    }

    static let blank: WorkspaceDocument = ["name": .string(""), "enabled": .bool(false), "trigger_event": .string("contact.created")]

    var isNew: Bool { id == nil }
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    /// Logic changes need Save; moving cards alone is persisted by the layout endpoint.
    var dirty: Bool {
        // A flow never saved is unsaved as soon as it has a name or a step, as a template does.
        if isNew { return !current.name.trimmedField.isEmpty || !current.graph.steps.isEmpty }
        return current.name != baseline.name || current.enabled != baseline.enabled || current.trigger != baseline.trigger
            || current.filter != baseline.filter || !current.graph.sameLogic(as: baseline.graph)
    }
    var layoutDirty: Bool { !isNew && current.graph.sameLogic(as: baseline.graph) && current.graph != baseline.graph }
    var issues: [AutomationGraph.Issue] { current.graph.issues(trigger: current.trigger) }
    var blocking: [AutomationGraph.Issue] { issues.filter(\.blocking) }

    private func adopt(_ flow: WorkspaceDocument) {
        if !flow.recordID.isEmpty { id = flow.recordID }
        serverVersion = flow.text("updated_at")
        inboundURL = flow.text("inbound_url")
        savedNodeIDs = Set(AutomationGraph(flow.object("graph")).nodes.map(\.recordID))
        adoption += 1
    }

    // MARK: History

    /// Applies one edit. Changes to the same field within a moment undo together.
    func commit(_ coalesce: String? = nil, _ change: (inout Snapshot) -> Void) {
        var next = current
        change(&next)
        guard next != current else { return }
        let now = Date()
        if coalesce == nil || coalesce != coalesceKey || now.timeIntervalSince(coalesceAt) > 1.2 {
            past.append(current)
            if past.count > 100 { past.removeFirst() }
        }
        coalesceKey = coalesce
        coalesceAt = now
        future = []
        current = next
        revision &+= 1
        persistLocally()
    }

    func undo() {
        guard let previous = past.popLast() else { return }
        future.append(current)
        current = previous
        revision &+= 1
        coalesceKey = nil
        persistLocally()
    }

    func redo() {
        guard let next = future.popLast() else { return }
        past.append(current)
        current = next
        revision &+= 1
        coalesceKey = nil
        persistLocally()
    }

    // MARK: Server

    /// Starts again from what the server holds, dropping local edits and history.
    func reseed(_ flow: WorkspaceDocument) {
        let snapshot = Snapshot(flow)
        current = snapshot
        revision &+= 1
        baseline = snapshot
        past = []
        future = []
        remote = nil
        adopt(flow)
        clearLocal()
    }

    /// Turning on a flow with AI steps, or adding one to a flow that is on, sends events to the AI services.
    func requireAI(_ consent: AIConsent, overwrite: Bool = false) async throws {
        guard current.enabled else { return }
        let served = overwrite ? remote.map(Snapshot.init) ?? baseline : baseline
        let known = !isNew && served.enabled ? served.graph.aiSteps() : []
        if !Set(current.graph.aiSteps()).isSubset(of: known) { try await consent.require() }
    }

    /// Creates or saves without overwriting a teammate's newer save unless `overwrite`; edits made during the save stay unsaved on the device.
    func save(_ api: APIClient, overwrite: Bool = false) async throws {
        guard !saving else { throw WorkspaceIssue("A save is already running.") }
        let blockers = blocking
        if let first = blockers.first {
            throw WorkspaceIssue(blockers.count == 1 ? first.message : "\(blockers.count) steps need setup. \(first.message)")
        }
        saving = true
        defer { saving = false }
        let sent = current
        let sentRevision = revision
        let body = sent.body
        let response: WorkspaceValue
        if let id {
            if !overwrite {
                let fresh: WorkspaceValue = try await api.get("automations/\(id)")
                let flow = fresh.record.object("automation")
                if !serverVersion.isEmpty, flow.text("updated_at") != serverVersion {
                    remote = flow
                    throw WorkspaceIssue("A teammate saved this automation while you were editing. Review their version or keep yours.")
                }
            }
            response = try await api.change(.patch, "automations/\(id)", body)
        } else {
            response = try await api.change(.post, "automations", body)
        }
        let saved = response.record.object("automation")
        let wasNew = id == nil
        if wasNew, saved.recordID.isEmpty {
            // Saving again would create a second copy; the local copy stays for reference.
            throw WorkspaceIssue("The automation was created, but the server didn't return it. Open it from the list rather than saving again.")
        }
        let previousScope = scope
        // Keep the layout the editor showed when it sent; the server echoes the graph it stored.
        var stored = saved.isEmpty ? sent : Snapshot(saved)
        stored.graph = sent.graph.healed
        baseline = stored
        remote = nil
        if !saved.isEmpty { adopt(saved) } else { savedNodeIDs = Set(sent.graph.healed.nodes.map(\.recordID)) }
        if wasNew, id != nil {
            // The unsaved copy was filed as a new flow; from now on it belongs to this id.
            EditorDraftVault.clear(Self.draftFolder, previousScope)
            rebind()
        }
        if revision == sentRevision {
            current = baseline
            revision &+= 1
            clearLocal()
        } else {
            // Edits made during the save are still unsaved.
            persistLocally()
        }
    }

    /// Persists card positions only. Retries are safe and it does not count as a content change.
    func saveLayout(_ api: APIClient) async throws {
        guard let id, layoutDirty, !saving else { return }
        let sent = current.graph
        let sentAdoption = adoption
        let positions = sent.positions(known: savedNodeIDs)
        guard !positions.isEmpty else { return }
        var start = 0
        while start < positions.count {
            let batch = Array(positions[start..<min(start + Self.layoutBatch, positions.count)])
            try await api.change(.patch, "automations/\(id)/layout", ["positions": .array(batch)])
            start += Self.layoutBatch
        }
        // Only the positions sent are saved; a move made since, or a newer server copy, is left as it is.
        guard adoption == sentAdoption, baseline.graph.sameLogic(as: sent) else { return }
        baseline.graph = sent
        persistLocally()
    }

    /// Reads the server copy after a realtime nudge. Without local edits it is adopted at once.
    func refresh(_ api: APIClient) async -> Bool {
        guard let id, !saving else { return false }
        let startedAt = adoption
        guard let fresh: WorkspaceValue = try? await api.get("automations/\(id)") else { return false }
        // A save or another read finished while this one ran; its answer may be older.
        guard startedAt == adoption, !saving else { return false }
        let flow = fresh.record.object("automation")
        guard !flow.isEmpty, flow.text("updated_at") != serverVersion else { return false }
        if dirty || layoutDirty { remote = flow } else { reseed(flow) }
        return true
    }

    // MARK: Local copy

    private(set) var scope: EditorDraftScope?
    private var owner: WorkspaceOwner?
    /// The member and workspace allowed to keep a copy now; nil once editing is no longer allowed here.
    private var access: @MainActor () -> WorkspaceOwner? = { nil }

    /// Files the local copy per server, member, workspace and automation; writes only while `access` still answers with the same member and workspace.
    func bind(owner: WorkspaceOwner?, access: @escaping @MainActor () -> WorkspaceOwner?) {
        self.owner = owner
        self.access = access
        rebind()
    }

    private func rebind() {
        scope = EditorDraftScope(owner: owner, resource: "automation:" + (id ?? "new"))
    }

    private func persistLocally() {
        guard let scope else { return }
        guard dirty || layoutDirty else { clearLocal(); return }
        EditorDraftVault.write(Self.draftFolder, scope, base: serverVersion, draft: current.stored, current: access())
    }

    func clearLocal() {
        EditorDraftVault.clear(Self.draftFolder, scope)
    }

    /// Finds a copy left from an earlier session that still differs from what is open.
    func loadLocal() {
        guard let scope, access() == scope.owner, let record = EditorDraftVault.read(Self.draftFolder, scope) else { return }
        let draft = record.draft
        // Never offered in place of the server copy when it is not a readable automation.
        guard draft["graph"] != nil || draft["trigger_event"] != nil else { clearLocal(); return }
        let snapshot = Snapshot(draft)
        // The copy of what is already on screen is kept: it is the backup of these very edits.
        guard snapshot != current, !dirty else { return }
        recovered = snapshot
        recoveredAt = record.savedAt
        recoveredBase = record.base
        recoveredStale = !isNew && !record.base.isEmpty && record.base != serverVersion
    }

    /// Restores the recovered copy as one undoable edit; if it came from an older version, the next save conflicts instead of overwriting.
    func restoreRecovered() {
        guard let snapshot = recovered, access() == scope?.owner else { return }
        recovered = nil
        if recoveredStale { serverVersion = recoveredBase }
        commit { $0 = snapshot }
    }

    func discardRecovered() {
        recovered = nil
        clearLocal()
    }

    /// Drops the offer without touching the file, as when the editor closes or the member can no longer edit.
    func forgetRecovered() {
        recovered = nil
    }
}

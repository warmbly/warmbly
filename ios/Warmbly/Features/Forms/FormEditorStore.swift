import SwiftUI
import UIKit

/// Why a form could not be opened, kept apart so the screen can say which.
enum FormLoadIssue: Equatable {
    case missing
    case forbidden(String)
    case failed(String)

    init(_ error: Error) {
        if case let APIError.server(status, payload) = error {
            if status == 404 { self = .missing; return }
            if status == 403 { self = .forbidden(payload?.message ?? "Your role can't open forms."); return }
        }
        self = .failed(error.localizedDescription)
    }
}

/// A save that met a teammate's edit to the same part of the form.
struct FormConflict: Identifiable {
    let id = UUID()
    let keys: [String]
    let theirs: WorkspaceDocument

    var summary: String {
        keys.map(FormEditorStore.sectionName).joined(separator: ", ")
    }
}

/// The sign-in, server, member, workspace and access a read or write of a form belongs to.
struct FormReadScope: Equatable {
    let owner: WorkspaceOwner
    let origin: String
    let identity: Int
    /// The session's sign-in (`SessionStore.clientPreviewSignIn`), so an old screen never acts for a new sign-in.
    let signIn: Int
    let access: String

    /// Nil while no workspace is open or a switch is under way.
    @MainActor init?(_ session: SessionStore, identity: Int) {
        guard let owner = session.workspaceOwner, !session.isSwitchingOrganization else { return nil }
        self.owner = owner
        origin = APIClient.originKey()
        self.identity = identity
        signIn = session.clientPreviewSignIn
        access = session.shellIdentity
    }

    /// Same member on the same server under the same sign-in; access may differ.
    func sameMember(_ other: FormReadScope) -> Bool {
        owner == other.owner && origin == other.origin && identity == other.identity && signIn == other.signIn
    }
}

/// One form's editing session: the server copy, the draft, history and the save that reconciles them.
@MainActor @Observable
final class FormEditorStore {
    nonisolated static let editableKeys = ["name", "fields", "design", "success_message", "redirect_url", "campaign_id",
                               "category_ids", "segment_ids", "allowed_domains", "captcha_enabled", "triage_enabled"]

    nonisolated static func sectionName(_ key: String) -> String {
        switch key {
        case "fields": "fields"
        case "design": "design"
        case "name": "name"
        case "success_message", "redirect_url": "after-submit settings"
        case "campaign_id", "category_ids", "segment_ids": "lead capture"
        case "allowed_domains": "embed domains"
        default: "spam protection"
        }
    }

    let formID: String
    private(set) var server: WorkspaceDocument = [:]
    private(set) var baseline: WorkspaceDocument = [:]
    private(set) var draft: WorkspaceDocument = [:]
    private(set) var loadIssue: FormLoadIssue?
    private(set) var loaded = false
    /// Who the content on screen was read for; nil until a verified read lands.
    private(set) var scope: FormReadScope?
    var loadedOrg: String? { scope?.owner.orgID }
    /// A problem with the latest read or write while the last good copy stays on screen.
    var notice: String?
    var config: WorkspaceDocument = [:]
    var selection: String?
    var conflict: FormConflict?
    var redirectError: String?
    /// The forms domain changed since the form was read, so its share address is not shown until it is read again.
    var linksStale = false
    var recovery: FormRecovery.Saved?

    private var undoStack: [WorkspaceDocument] = []
    private var redoStack: [WorkspaceDocument] = []
    private var lastCoalesce: (key: String, at: Date)?
    private var recoveryScope: EditorDraftScope?
    private var recoveryTask: Task<Void, Never>?
    /// The member and workspace allowed to keep a copy now; nil once editing is no longer allowed here.
    private var access: @MainActor () -> WorkspaceOwner? = { nil }
    /// The scope the session holds now, under the sign-in of the latest read.
    private var live: @MainActor () -> FormReadScope? = { nil }
    /// Bumped by every read and every adopted write, so only the latest answer lands.
    private var readGeneration = 0
    private(set) var saving = false

    init(formID: String) { self.formID = formID }

    var path: String { "forms/\(formID)" }
    var status: String { server.text("status", "draft") }
    var isPublished: Bool { status == "published" }
    var dirty: Bool { Self.normalized(draft) != Self.normalized(baseline) }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var fields: [WorkspaceDocument] { draft.rows("fields") }
    var design: WorkspaceDocument { draft.object("design") }
    var issues: [FormIssue] {
        FormValidation.fieldIssues(fields) + FormValidation.designIssues(design) + FormValidation.settingsIssues(draft)
    }

    // MARK: Loading

    /// Reads the form for the session's member, workspace, access and sign-in now; only the latest read lands.
    func load(_ api: APIClient, session: SessionStore) async {
        readGeneration += 1
        let generation = readGeneration
        let identity = await api.identity
        guard generation == readGeneration, let requested = FormReadScope(session, identity: identity) else { return }
        live = { FormReadScope(session, identity: identity) }
        access = { session.canAct(.manageContacts) ? session.workspaceOwner : nil }
        // Content read for another member, server or sign-in never meets this one's.
        if let held = scope, !held.sameMember(requested) { clearContent() }
        let current = { [weak self] () -> Bool in
            guard let self else { return false }
            return generation == self.readGeneration && !Task.isCancelled && self.live() == requested
        }
        do {
            let form: WorkspaceDocument = try await bound(requested) { try await api.get(self.path) }
            guard current() else { return }
            guard Self.isForm(form, id: formID, org: requested.owner.orgID) else {
                failRead(.failed("The server answered with a different or incomplete form."), requested)
                return
            }
            loadIssue = nil
            linksStale = false
            notice = nil
            adopt(form, keepEdits: loaded && dirty)
            scope = requested
            loaded = true
            recoveryScope = EditorDraftScope(owner: requested.owner, resource: "form:" + formID)
            if let recoveryScope, access() == recoveryScope.owner, !dirty, let saved = FormRecovery.read(recoveryScope),
               Self.normalized(saved.draft) != Self.normalized(baseline) {
                recovery = saved
            }
        } catch {
            guard current() else { return }
            failRead(FormLoadIssue(error), requested)
        }
        guard config.isEmpty, current() else { return }
        let read: WorkspaceDocument? = try? await bound(requested) { try await api.get("forms/config") }
        if let read, live() == requested { config = read }
    }

    /// A refused or missing form takes its content and actions off screen; a passing failure keeps the same member's copy.
    private func failRead(_ issue: FormLoadIssue, _ requested: FormReadScope) {
        switch issue {
        case .missing, .forbidden:
            keepOnDevice()
            clearContent()
            loadIssue = issue
        case .failed(let message):
            if loaded, scope?.sameMember(requested) == true {
                notice = "Couldn't refresh the form: \(message) Showing the last copy read; your edits are kept."
            } else {
                clearContent()
                loadIssue = issue
            }
        }
    }

    /// Writes unsaved edits to this device now, while the member they belong to is still the one signed in.
    private func keepOnDevice() {
        guard loaded, dirty, let recoveryScope else { return }
        recoveryTask?.cancel()
        FormRecovery.write(recoveryScope, draft: draft, base: baseline, current: access())
    }

    /// Forgets everything read or edited here; edits already kept on the device stay there.
    private func clearContent() {
        recoveryTask?.cancel()
        recoveryTask = nil
        server = [:]
        baseline = [:]
        draft = [:]
        undoStack.removeAll()
        redoStack.removeAll()
        lastCoalesce = nil
        selection = nil
        conflict = nil
        redirectError = nil
        recovery = nil
        recoveryScope = nil
        notice = nil
        scope = nil
        loaded = false
        config = [:]
    }

    /// Whether the content on screen was read for the session's member, workspace and access now.
    func isCurrent(_ session: SessionStore) -> Bool {
        guard loaded, loadIssue == nil, let scope else { return false }
        return FormReadScope(session, identity: scope.identity) == scope
    }

    /// Whether the content on screen belongs to the session's member, workspace, server and sign-in; access may differ.
    func shows(_ session: SessionStore) -> Bool {
        guard loaded, let scope, let now = FormReadScope(session, identity: scope.identity) else { return false }
        return now.sameMember(scope)
    }

    /// Runs `work` bound to `scope`'s member, workspace and sign-in, so an answer under another is discarded.
    private func bound<T>(_ scope: FormReadScope, _ work: () async throws -> T) async throws -> T {
        try await WorkspaceContext.$owner.withValue(scope.owner) {
            try await WorkspaceContext.$identity.withValue(scope.identity) { try await work() }
        }
    }

    nonisolated static let statuses: Set<String> = ["draft", "published", "archived"]

    /// A whole `models.Form` for exactly this id; optional parts may be absent (older servers) or null, never the wrong shape.
    nonisolated static func isForm(_ form: WorkspaceDocument, id: String, org: String) -> Bool {
        guard WorkspaceRecord.same(form, id), case .string? = form["name"],
              case .string(let status)? = form["status"], statuses.contains(status) else { return false }
        let owner = form.text("organization_id")
        guard owner.isEmpty || owner.lowercased() == org.lowercased() else { return false }
        let isText: (WorkspaceValue) -> Bool = { if case .string = $0 { true } else { false } }
        let isFlag: (WorkspaceValue) -> Bool = { if case .bool = $0 { true } else { false } }
        let isObject: (WorkspaceValue) -> Bool = { if case .object = $0 { true } else { false } }
        let isTexts: (WorkspaceValue) -> Bool = { if case .array(let items) = $0 { items.allSatisfy(isText) } else { false } }
        let isRows: (WorkspaceValue) -> Bool = { if case .array(let items) = $0 { items.allSatisfy(isObject) } else { false } }
        return shaped(form["fields"], isRows, required: true) && shaped(form["design"], isObject, required: true)
            && ["success_message", "redirect_url", "campaign_id"].allSatisfy { shaped(form[$0], isText) }
            && ["category_ids", "segment_ids", "allowed_domains"].allSatisfy { shaped(form[$0], isTexts) }
            && ["captcha_enabled", "triage_enabled"].allSatisfy { shaped(form[$0], isFlag) }
    }

    /// Null always fits (Go's empty slice or pointer); absent fits only an optional part.
    nonisolated private static func shaped(_ value: WorkspaceValue?, _ check: (WorkspaceValue) -> Bool, required: Bool = false) -> Bool {
        guard let value else { return !required }
        if case .null = value { return true }
        return check(value)
    }

    /// Parts an older server leaves out keep the copy already held, so an omission never clears them.
    private func completed(_ form: WorkspaceDocument) -> WorkspaceDocument {
        var out = form
        for key in Self.editableKeys where out[key] == nil {
            // `models.Form.CampaignID` is omitempty in every release: absent means no linked campaign.
            out[key] = Self.omittedWhenEmpty.contains(key) ? .null : server[key] ?? baseline[key]
        }
        return out
    }

    /// Editable parts the server omits when unset, rather than only when it predates them.
    nonisolated static let omittedWhenEmpty: Set<String> = ["campaign_id"]

    /// Takes a server copy as baseline; `keepEdits` keeps parts edited since the old baseline, so a teammate's change elsewhere is never sent back as a revert.
    private func adopt(_ form: WorkspaceDocument, keepEdits: Bool) {
        let form = completed(form)
        server = form
        let fresh = Self.editable(form)
        let previous = Self.normalized(baseline)
        baseline = fresh
        guard keepEdits else { return setDraftQuietly(fresh) }
        let mine = Self.normalized(draft)
        var rebased = draft
        for key in Self.editableKeys where mine[key] == previous[key] { rebased[key] = fresh[key] }
        if rebased != draft { draft = rebased }
    }

    private func setDraftQuietly(_ value: WorkspaceDocument) {
        recoveryTask?.cancel()
        draft = value
    }

    /// The editable slice of a form with every key present, so absent and empty compare equal.
    nonisolated static func editable(_ form: WorkspaceDocument) -> WorkspaceDocument {
        var out: WorkspaceDocument = [:]
        out["name"] = .string(form.text("name"))
        out["fields"] = .records(form.rows("fields"))
        out["design"] = .object(form.object("design"))
        out["success_message"] = .string(form.text("success_message"))
        out["redirect_url"] = .string(form.text("redirect_url"))
        out["campaign_id"] = form.text("campaign_id").isEmpty ? .null : .string(form.text("campaign_id"))
        out["category_ids"] = .strings(form.strings("category_ids"))
        out["segment_ids"] = .strings(form.strings("segment_ids"))
        out["allowed_domains"] = .strings(form.strings("allowed_domains"))
        out["captcha_enabled"] = .bool(form.flag("captcha_enabled"))
        out["triage_enabled"] = .bool(form.flag("triage_enabled"))
        return out
    }

    /// Drops empty optional values so a cleared hint and a never-set one are the same edit.
    nonisolated static func normalized(_ draft: WorkspaceDocument) -> WorkspaceDocument {
        var out = editable(draft)
        out["fields"] = .records(draft.rows("fields").map(compact))
        out["design"] = .object(compact(draft.object("design")))
        return out
    }

    nonisolated private static func compact(_ record: WorkspaceDocument) -> WorkspaceDocument {
        record.filter { _, value in
            switch value {
            case .null: false
            case .string(let text): !text.isEmpty
            default: true
            }
        }
    }

    // MARK: Editing

    /// Applies one edit as an undoable step. Typing into one control within a moment is one step.
    func edit(_ coalesce: String? = nil, _ change: (inout WorkspaceDocument) -> Void) {
        var next = draft
        change(&next)
        guard next != draft else { return }
        let now = Date()
        let merges = coalesce != nil && lastCoalesce?.key == coalesce && now.timeIntervalSince(lastCoalesce?.at ?? .distantPast) < 1.2
        if !merges {
            undoStack.append(draft)
            if undoStack.count > 150 { undoStack.removeFirst() }
        }
        redoStack.removeAll()
        lastCoalesce = coalesce.map { ($0, now) }
        draft = next
        scheduleRecoveryWrite()
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(draft)
        lastCoalesce = nil
        draft = previous
        scheduleRecoveryWrite()
        if let selection, !fields.contains(where: { $0.recordID == selection }) { self.selection = nil }
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(draft)
        lastCoalesce = nil
        draft = next
        scheduleRecoveryWrite()
    }

    func discard() {
        undoStack.append(draft)
        redoStack.removeAll()
        recoveryTask?.cancel()
        draft = baseline
        selection = nil
        recovery = nil
        FormRecovery.clear(recoveryScope)
    }

    /// A binding whose writes are undoable edits, coalesced per key.
    func binding(_ key: String) -> Binding<WorkspaceDocument> {
        Binding(get: { self.draft.object(key) }, set: { value in self.edit(key) { $0[key] = .object(value) } })
    }

    func value(_ key: String) -> Binding<WorkspaceDocument> {
        Binding(get: { self.draft }, set: { value in self.edit(key) { $0 = value } })
    }

    func fieldBinding(_ id: String) -> Binding<WorkspaceDocument>? {
        guard fields.contains(where: { $0.recordID == id }) else { return nil }
        return Binding(get: { self.fields.first { $0.recordID == id } ?? [:] }, set: { value in
            self.edit("field:\(id)") { draft in
                var rows = draft.rows("fields")
                guard let index = rows.firstIndex(where: { $0.recordID == id }) else { return }
                rows[index] = value
                draft["fields"] = .records(rows)
            }
        })
    }

    func designBinding() -> Binding<WorkspaceDocument> {
        Binding(get: { self.design }, set: { value in self.edit("design") { $0["design"] = .object(value) } })
    }

    func designBinding(_ key: String) -> Binding<WorkspaceDocument> {
        Binding(get: { self.design }, set: { value in
            self.edit("design:\(key)") { draft in
                var design = draft.object("design")
                design[key] = value[key]
                draft["design"] = .object(design)
            }
        })
    }

    private func updateFields(_ change: (inout [WorkspaceDocument]) -> Void) {
        edit { draft in
            var rows = draft.rows("fields")
            change(&rows)
            draft["fields"] = .records(rows)
        }
    }

    var takenIDs: Set<String> { Set(fields.map(\.recordID)) }

    @discardableResult
    func insert(_ kind: FormBlockKind, at index: Int? = nil) -> String? {
        guard fields.count < FormLimits.maxFields else { return nil }
        var field = FormCatalog.newField(kind, taken: takenIDs)
        if kind == .email, fields.contains(where: { $0.text("map_to") == "email" || $0.text("type") == "email" }) {
            field["map_to"] = nil
        }
        let id = field.recordID
        updateFields { rows in rows.insert(field, at: min(max(index ?? rows.count, 0), rows.count)) }
        selection = id
        return id
    }

    func duplicate(_ id: String) {
        guard fields.count < FormLimits.maxFields, let index = fields.firstIndex(where: { $0.recordID == id }) else { return }
        let copy = FormCatalog.duplicate(fields[index], taken: takenIDs)
        updateFields { $0.insert(copy, at: index + 1) }
        selection = copy.recordID
    }

    func remove(_ ids: Set<String>) {
        updateFields { $0.removeAll { ids.contains($0.recordID) } }
        if let selection, ids.contains(selection) { self.selection = nil }
    }

    /// Moves a block so it lands before the block at `slot` in the current order (`count` = last).
    func move(_ id: String, toSlot slot: Int) {
        guard let from = fields.firstIndex(where: { $0.recordID == id }) else { return }
        let target = from < slot ? slot - 1 : slot
        guard target != from, (0...fields.count).contains(slot) else { return }
        updateFields { rows in
            let item = rows.remove(at: from)
            rows.insert(item, at: min(max(target, 0), rows.count))
        }
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        updateFields { $0.move(fromOffsets: source, toOffset: destination) }
    }

    func step(_ id: String, by delta: Int) {
        guard let from = fields.firstIndex(where: { $0.recordID == id }) else { return }
        let to = from + delta
        guard fields.indices.contains(to) else { return }
        updateFields { $0.swapAt(from, to) }
    }

    var pageCount: Int { fields.filter { FormBlockKind(field: $0) == .pageBreak }.count + 1 }

    /// Moves a block to the end of a builder page (1-based); `pageCount + 1` opens a new page for it.
    func move(_ id: String, toPage page: Int) {
        guard let from = fields.firstIndex(where: { $0.recordID == id }) else { return }
        if page > pageCount {
            let breakField = FormCatalog.newField(.pageBreak, taken: takenIDs)
            updateFields { rows in
                let item = rows.remove(at: from)
                rows.append(breakField)
                rows.append(item)
            }
            return
        }
        var breaksSeen = 0
        var slot = fields.count
        for (index, field) in fields.enumerated() where FormBlockKind(field: field) == .pageBreak {
            breaksSeen += 1
            if breaksSeen == page { slot = index; break }
        }
        move(id, toSlot: slot)
    }

    /// Sets this block and its neighbour to half width so they share a row.
    func pairWithNext(_ id: String) {
        guard let index = fields.firstIndex(where: { $0.recordID == id }), fields.indices.contains(index + 1) else { return }
        updateFields { rows in
            rows[index]["width"] = .string("half")
            rows[index + 1]["width"] = .string("half")
        }
    }

    func setWidth(_ id: String, half: Bool) {
        guard let index = fields.firstIndex(where: { $0.recordID == id }) else { return }
        updateFields { rows in rows[index]["width"] = half ? .string("half") : nil }
    }

    func applyPreset(_ preset: FormThemePreset) {
        edit { $0["design"] = .object(preset.apply(to: $0.object("design"))) }
    }

    // MARK: Saving

    enum SaveResult { case saved, conflicted, unchanged }

    /// Saves, merging teammates' edits to other parts (a clash on the same part is `conflict`); edits made meanwhile are rebased and kept, and nothing is resent.
    func save(_ api: APIClient, status nextStatus: String? = nil, overwrite: Bool = false) async throws -> SaveResult {
        guard !saving else { throw WorkspaceIssue("A save is already running.") }
        if let issue = issues.first {
            if let id = issue.fieldID { selection = id }
            throw WorkspaceIssue(issue.message)
        }
        let context = try writeContext()
        saving = true
        defer { saving = false }
        let read: WorkspaceDocument = try await bound(context) { try await api.get(self.path) }
        try await ensure(api, context, written: false)
        guard Self.isForm(read, id: formID, org: context.owner.orgID) else {
            throw WorkspaceIssue("The server answered with a different or incomplete form, so nothing was saved. Your edits are kept.")
        }
        let current = completed(read)
        // Everything below is decided from one consistent draft, taken after the read.
        let sent = draft
        let theirs = Self.normalized(Self.editable(current))
        let base = Self.normalized(baseline)
        let mine = Self.normalized(sent)
        let theirChanges = Self.editableKeys.filter { theirs[$0] != base[$0] }
        let clashes = theirChanges.filter { mine[$0] != base[$0] && mine[$0] != theirs[$0] }
        if !clashes.isEmpty && !overwrite {
            conflict = FormConflict(keys: clashes, theirs: current)
            return .conflicted
        }
        var merged = sent
        for key in theirChanges where !clashes.contains(key) {
            if mine[key] == base[key] { merged[key] = Self.editable(current)[key] }
        }
        let mergedNormalized = Self.normalized(merged)
        var body: WorkspaceDocument = [:]
        for key in Self.editableKeys where mergedNormalized[key] != theirs[key] {
            body[key] = merged[key] ?? .null
        }
        if body["name"] != nil {
            let name = merged.text("name").trimmedField
            body["name"] = .string(name.isEmpty ? "Untitled form" : name)
        }
        if let nextStatus, current.text("status") != nextStatus { body["status"] = .string(nextStatus) }
        guard !body.isEmpty else {
            settle(current, sent: sent)
            return .unchanged
        }
        let reply: WorkspaceValue
        do {
            reply = try await bound(context) { try await api.change(.patch, self.path, body) }
        } catch let failure as APIError where failure.code == "redirect_target_not_own_domain" {
            redirectError = failure.localizedDescription
            throw failure
        }
        try await ensure(api, context, written: true)
        redirectError = nil
        conflict = nil
        // A whole form in the reply is checked like a read-back; anything else is read back first.
        var landed = reply.record
        if !Self.isForm(landed, id: formID, org: context.owner.orgID) {
            do {
                landed = try await bound(context) { try await api.get(self.path) }
            } catch {
                throw WorkspaceIssue(Self.unconfirmed)
            }
            try await ensure(api, context, written: true)
            guard Self.isForm(landed, id: formID, org: context.owner.orgID) else { throw WorkspaceIssue(Self.unconfirmed) }
        }
        landed = completed(landed)
        let before = Self.normalized(Self.editable(current))
        var intended = merged
        for key in Self.editableKeys where body[key] != nil { intended[key] = body[key] }
        // The server stores its default for a cleared success message (`models.FormDefaultSuccessMsg`).
        if intended.text("success_message").trimmedField.isEmpty { intended["success_message"] = .string(Self.defaultSuccessMessage) }
        let wanted = Self.normalized(intended)
        let now = Self.normalized(Self.editable(landed))
        // A part still as it was before the write went unconfirmed; one the server reshaped (trimmed, clamped, defaulted) landed.
        let missing = Self.editableKeys.filter { body[$0] != nil && now[$0] != wanted[$0] && now[$0] == before[$0] }
        settle(landed, sent: sent, keep: missing)
        guard missing.isEmpty else {
            throw WorkspaceIssue("The server didn't confirm your changes to the \(Set(missing.map(Self.sectionName)).sorted().joined(separator: ", ")), so those edits are kept here and nothing was sent again. Reload the form to check what it holds, then save again if they're still needed.")
        }
        return try confirmStatus(landed, nextStatus)
    }

    nonisolated static let defaultSuccessMessage = "Thanks! Your submission has been received."

    nonisolated static let unconfirmed = "The server accepted the save but its answer couldn't be read, so your edits are kept. Reload the form to check what was saved before saving again."

    private func confirmStatus(_ form: WorkspaceDocument, _ nextStatus: String?) throws -> SaveResult {
        guard let nextStatus, form.text("status") != nextStatus else { return .saved }
        throw WorkspaceIssue("Your changes were saved, but the form is still \(form.text("status").workspaceLabel.lowercased()). Try again.")
    }

    /// The scope a write starts under: the one the content on screen was read for, still current.
    private func writeContext() throws -> FormReadScope {
        guard loaded, loadIssue == nil, let scope, live() == scope, access() == scope.owner else {
            throw WorkspaceIssue(WorkspaceAsk<Void>.outdated)
        }
        return scope
    }

    /// After a suspension: the same sign-in, member, workspace, access and form as when the write began.
    private func ensure(_ api: APIClient, _ context: FormReadScope, written: Bool) async throws {
        let identity = await api.identity
        guard identity == context.identity, live() == context, scope == context, !Task.isCancelled else {
            throw WorkspaceIssue(written
                ? "The workspace, account or your access changed while saving. Your edits are kept; reopen the form to check what was saved."
                : WorkspaceAsk<Void>.outdated)
        }
    }

    /// Adopts what the server now holds. Parts edited after `sent` was taken, and `keep`, stay as edited.
    private func settle(_ form: WorkspaceDocument, sent: WorkspaceDocument, keep: [String] = []) {
        readGeneration += 1
        notice = nil
        let later = Self.normalized(draft)
        let before = Self.normalized(sent)
        let edited = Self.editableKeys.filter { later[$0] != before[$0] || keep.contains($0) }
        server = form
        baseline = Self.editable(form)
        var next = baseline
        for key in edited { next[key] = draft[key] }
        if edited.isEmpty {
            setDraftQuietly(next)
            FormRecovery.clear(recoveryScope)
        } else {
            draft = next
            scheduleRecoveryWrite()
        }
    }

    /// Takes the teammate's version of the clashing parts and keeps the rest of the draft.
    func acceptTheirs(_ conflict: FormConflict) {
        let theirs = Self.editable(conflict.theirs)
        edit { draft in for key in conflict.keys { draft[key] = theirs[key] } }
        var base = baseline
        for key in conflict.keys { base[key] = theirs[key] }
        baseline = base
        self.conflict = nil
    }

    /// Changes only the status; edits stay as they are and the new status is adopted only once the server shows it.
    func changeStatus(_ api: APIClient, to status: String) async throws {
        let context = try writeContext()
        let reply = try await bound(context) { try await api.change(.patch, self.path, ["status": .string(status)]) }
        try await ensure(api, context, written: true)
        var form = reply.record
        if !Self.isForm(form, id: formID, org: context.owner.orgID) {
            do {
                form = try await bound(context) { try await api.get(self.path) }
            } catch {
                throw WorkspaceIssue("The server accepted the change but its answer couldn't be read. Reload the form to see its status.")
            }
            try await ensure(api, context, written: true)
            guard Self.isForm(form, id: formID, org: context.owner.orgID) else {
                throw WorkspaceIssue("The server answered with a different or incomplete form. Reload it to see its status.")
            }
        }
        readGeneration += 1
        adopt(form, keepEdits: true)
        guard form.text("status") == status else {
            throw WorkspaceIssue("The server didn't confirm the change; the form is \(form.text("status").workspaceLabel.lowercased()).")
        }
    }

    // MARK: Brand images

    /// A brand-image change as chosen: the image, the asset shown then, and the read scope it was chosen under.
    struct AssetTicket: Equatable {
        let kind: FormAssetKind
        let scope: FormReadScope
        let current: String
    }

    /// Images with a change on the wire; at most one per image.
    private(set) var assetChanges: Set<FormAssetKind> = []

    nonisolated static let assetOutdated = "The form, workspace, account or your access changed since you chose this, so the image wasn't changed. Check the form and try again."

    /// Binds a change to the verified form on screen now; nil when it can't be edited here or one is already running.
    func assetTicket(_ kind: FormAssetKind) -> AssetTicket? {
        guard !assetChanges.contains(kind), let scope = try? writeContext() else { return nil }
        return AssetTicket(kind: kind, scope: scope, current: server.text(kind.urlKey))
    }

    /// Whether a chosen change may still go out: same form, image, asset, member, access and sign-in.
    func assetCurrent(_ ticket: AssetTicket) -> Bool {
        loaded && loadIssue == nil && scope == ticket.scope && live() == ticket.scope && access() == ticket.scope.owner
            && server.text(ticket.kind.urlKey) == ticket.current && !Task.isCancelled
    }

    /// Uploads `file`, or removes the image when nil. Saves at once; the draft, other images and selection are untouched.
    func changeAsset(_ api: APIClient, _ ticket: AssetTicket, file: APIClient.UploadFile?) async throws {
        guard assetCurrent(ticket), !assetChanges.contains(ticket.kind) else { throw WorkspaceIssue(Self.assetOutdated) }
        let identity = await api.identity
        guard identity == ticket.scope.identity, assetCurrent(ticket), !assetChanges.contains(ticket.kind) else {
            throw WorkspaceIssue(Self.assetOutdated)
        }
        assetChanges.insert(ticket.kind)
        defer { assetChanges.remove(ticket.kind) }
        let generation = readGeneration
        let route = "\(path)/assets/\(ticket.kind.rawValue)"
        let reply: WorkspaceValue = try await bound(ticket.scope) {
            if let file { return try await api.postMultipart(route, fields: [:], file: file) }
            return try await api.change(.delete, route)
        }
        let after = await api.identity
        let noun = ticket.kind.title.lowercased()
        guard after == ticket.scope.identity, scope == ticket.scope, live() == ticket.scope else {
            throw WorkspaceIssue("The workspace, account or your access changed while the \(noun) was saving. Reopen the form to check which image it shows.")
        }
        let record = reply.record
        let key = ticket.kind.urlKey
        // Only this form's record with this image's URL as asked (empty after a removal) counts as landed.
        guard Self.isForm(record, id: formID, org: ticket.scope.owner.orgID), case .string(let landed)? = record[key],
              file == nil ? landed.isEmpty : (landed != ticket.current && URL(string: landed)?.scheme?.lowercased() == "https") else {
            throw WorkspaceIssue("The server took the request but didn't confirm the new \(noun). Reload the form to check which image it shows before changing it again.")
        }
        // A read that landed meanwhile showing another image for this slot is newer than this answer.
        guard generation == readGeneration || server.text(key) == ticket.current else {
            notice = "The \(noun) changed while yours was saving. Reload the form to check which one it shows."
            return
        }
        readGeneration += 1
        server[key] = .string(landed)
        if let stamp = record["updated_at"] { server["updated_at"] = stamp }
    }

    /// Restores the device copy as one undoable edit, applying only the parts it changed so a teammate's later save elsewhere is kept.
    func restoreRecovery() {
        guard let recovery, let scope = recoveryScope, access() == scope.owner else { return }
        let saved = Self.editable(recovery.draft)
        let savedNormalized = Self.normalized(recovery.draft)
        let from = recovery.base.map(Self.normalized)
        edit { draft in
            for key in Self.editableKeys where from == nil || savedNormalized[key] != from?[key] {
                draft[key] = saved[key]
            }
        }
        self.recovery = nil
    }

    func dropRecovery() {
        recoveryTask?.cancel()
        recovery = nil
        FormRecovery.clear(recoveryScope)
    }

    /// Access went away: stop writing for this screen; a different member signing in drops this content from memory, leaving the device copy in its scope.
    func abandon(next: WorkspaceOwner?) {
        readGeneration += 1
        recoveryTask?.cancel()
        recoveryTask = nil
        recovery = nil
        access = { nil }
        if let next, let scope, next.userID != scope.owner.userID { clearContent() }
    }

    private func scheduleRecoveryWrite() {
        guard loaded, let scope = recoveryScope else { return }
        recoveryTask?.cancel()
        recoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled else { return }
            // Read when it lands, so a save that finished meanwhile is not undone by an older copy.
            if self.dirty {
                FormRecovery.write(scope, draft: self.draft, base: self.baseline, current: self.access())
            } else {
                FormRecovery.clear(scope)
            }
        }
    }
}

/// Unsaved form drafts per server, member, workspace and form, so a crash loses nothing and sign-out removes them.
@MainActor
enum FormRecovery {
    static let folder = "FormDrafts"

    struct Saved {
        var savedAt: Date
        var draft: WorkspaceDocument
        /// The server version the draft was edited from, when known.
        var base: WorkspaceDocument?
    }

    static func read(_ scope: EditorDraftScope) -> Saved? {
        guard let record = EditorDraftVault.read(folder, scope) else { return nil }
        let draft = record.draft.object("draft")
        // A copy that isn't a readable form is never offered in place of the server's.
        guard draft["fields"] != nil || draft["name"] != nil else {
            clear(scope)
            return nil
        }
        let base = record.draft.object("base")
        return Saved(savedAt: record.savedAt, draft: draft, base: base.isEmpty ? nil : base)
    }

    static func write(_ scope: EditorDraftScope, draft: WorkspaceDocument, base: WorkspaceDocument, current: WorkspaceOwner?) {
        EditorDraftVault.write(folder, scope, base: "", draft: ["draft": .object(draft), "base": .object(base)], current: current)
    }

    static func clear(_ scope: EditorDraftScope?) {
        EditorDraftVault.clear(folder, scope)
    }
}

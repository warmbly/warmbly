import SwiftUI

extension CampaignStep {
    var editableFields: WorkspaceDocument {
        var fields: WorkspaceDocument = [
            "name": .string(name ?? ""), "kind": .string(stepKind),
            "wait_after": .integer(waitAfter ?? 0), "thread_reply": .bool(threadReply ?? true),
            "subject": .string(subject ?? ""), "body_plain": .string(bodyPlain ?? ""),
            "body_html": .string(bodyHTML ?? ""), "body_code": .bool(bodyCode ?? false),
            "body_sync": .bool(bodySync ?? true)
        ]
        if let action { fields["action"] = .object(action.data) }
        // The saved routing verbatim; routing this build can't read stays out of the draft so it is never sent.
        if var routing = storedRouting {
            if routing["branches"] == nil || routing["branches"] == .null { routing["branches"] = .array([]) }
            fields["conditions"] = .object(routing)
        }
        return fields
    }

    var acceptsFollowUp: Bool {
        !routingUnreadable && branches.isEmpty && action?.type != "end" && action?.type != "switch"
    }

    /// Whether a restricted member may edit this step: email, wait and end only.
    var scopeEditable: Bool {
        stepKind != "action" || CampaignAccess.scopedStepActions.contains(action?.type ?? "")
    }
}

struct CampaignStepEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let campaignID: String
    let store: CampaignStepsStore
    let step: CampaignStep?
    let snapshot: [CampaignStep]
    @State private var draft: WorkspaceDocument
    /// What the server holds, including any condition keys this build does not model.
    @State private var baseline: WorkspaceDocument
    @State private var from: String
    /// A save that only partly landed or could not be confirmed; closing it returns to the sequence.
    @State private var outcome: Outcome?
    /// The body and Idempotency-Key of a create the server refused, reused only by a rerun of that same body.
    @State private var createKey: (body: WorkspaceDocument, key: String)?
    /// The step a create confirmed, so a rerun links it instead of adding a second one.
    @State private var createdID: String?
    /// A create went out with no readable answer; nothing is created again from this editor.
    @State private var createUnresolved = false

    private struct Outcome {
        var title: String
        var message: String
    }

    init(campaignID: String, store: CampaignStepsStore, step: CampaignStep? = nil) {
        self.campaignID = campaignID
        self.store = store
        self.step = step
        snapshot = store.steps
        let last = store.steps.last
        _from = State(initialValue: step == nil && last?.acceptsFollowUp == true ? last?.id ?? "" : "")
        let initial = step?.editableFields ?? [
            "kind": .string("email"), "name": .string("Step \((last?.position ?? 0) + 1)"),
            "wait_after": .integer(last == nil ? 0 : 1), "thread_reply": .bool(last != nil)
        ]
        _draft = State(initialValue: initial)
        _baseline = State(initialValue: initial)
    }

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var path: String { "campaigns/\(campaignID)/steps" }
    private var kind: String { draft.text("kind") }
    private var isFirstEmail: Bool {
        !snapshot.prefix { $0.id != step?.id }.contains(where: \.isEmail)
    }
    private var dirty: Bool { draft != baseline }

    private var valid: Bool {
        if draft.text("name").trimmedField.isEmpty { return false }
        if kind == "email" {
            if (isFirstEmail || !draft.flag("thread_reply")) && draft.text("subject").trimmedField.isEmpty { return false }
            return !draft.text("body_plain").trimmedField.isEmpty || !draft.text("body_html").trimmedField.isEmpty
        }
        if kind == "wait" { return draft.object("action").int("wait_minutes") > 0 }
        let type = draft.object("action").text("type")
        return !type.isEmpty && access.stepActionAllowed(type)
    }

    private var hasRoutes: Bool { draft.object("action").text("type") != "end" }

    /// What the server would refuse, checked only on parts this edit sends so untouched saved data never blocks.
    private var issues: [String] {
        var out: [String] = []
        if kind == "action", step == nil || draft["action"] != baseline["action"] {
            out += CampaignActionFields.issues(draft.object("action"))
        }
        if hasRoutes, step == nil || draft.object("conditions") != baseline.object("conditions") {
            out += CampaignBranchRules.issues(routes: draft.object("conditions").rows("branches"))
        }
        return out
    }

    private var warnings: [String] {
        kind == "action" ? CampaignActionFields.warnings(draft.object("action")) : []
    }

    private var kinds: [(String, String)] {
        [("email", "Email"), ("wait", "Wait"), ("action", access.restricted ? "End" : "Action")]
    }

    var body: some View {
        WorkspaceEditor(step == nil ? "New step" : "Edit step",
                        valid: valid && issues.isEmpty && outcome == nil && !createUnresolved && (step == nil || dirty),
                        confirmation: confirmation, save: save) {
            Section {
                WorkspaceFields(data: $draft, fields: [
                    .init("name", "Step name", required: true),
                    .init("kind", "Step type", .options(kinds))
                ])
                if step == nil, !snapshot.isEmpty {
                    Picker("Connect after", selection: $from) {
                        Text("Leave unconnected").tag("")
                        ForEach(parents) { item in
                            Text("\(item.position ?? 0). \(StepMeta.title(item))").tag(item.id)
                        }
                    }
                }
                Stepper("Wait \(draft.int("wait_after")) days before this step", value: Binding(
                    get: { draft.int("wait_after") },
                    set: { draft["wait_after"] = .integer($0) }
                ), in: 0...60)
            } footer: {
                if step == nil { Text("Nothing is created until you save.") }
            }
            if kind == "email" {
                if !isFirstEmail {
                    Toggle("Reply in the same thread", isOn: $draft.flag("thread_reply"))
                }
                CampaignCopyFields(data: $draft, campaignID: campaignID, stepID: step?.id,
                                   subjectNeeded: isFirstEmail || !draft.flag("thread_reply"))
            } else if kind == "wait" {
                Section("Delay") {
                    WorkspaceFields(data: $draft.object("action"), fields: [
                        .init("wait_minutes", "Minutes", .number, required: true)
                    ])
                    if draft.object("action").int("wait_minutes") > 0 {
                        Text(StepMeta.duration(draft.object("action").int("wait_minutes"))).foregroundStyle(WTheme.inkSecondary)
                    }
                }
            } else {
                CampaignActionFields(data: $draft.object("action"))
            }
            if hasRoutes, step == nil || draft["conditions"] != nil {
                CampaignBranchFields(routes: $draft.object("conditions").rows("branches"),
                                     targets: snapshot.filter { $0.id != step?.id }, action: draft.object("action"))
            } else if hasRoutes, step?.routingUnreadable == true {
                Section("Routes") {
                    Label("This step's routes are saved in a form this app can't read, so they stay exactly as saved and can't be changed here.",
                          systemImage: "questionmark.diamond")
                        .font(.footnote)
                }
            }
            if !issues.isEmpty || !warnings.isEmpty {
                Section {
                    ForEach(issues, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
                    ForEach(warnings, id: \.self) { Label($0, systemImage: "info.circle").foregroundStyle(WTheme.warning) }
                } header: {
                    Text("Before you save")
                } footer: {
                    Text(issues.isEmpty ? "These don't block saving." : "Red items block saving until they're fixed.")
                }
            }
            if let step, access.testSend, step.isEmail {
                // Tests send the saved step, so unsaved edits would not be what arrives.
                let placementReadable = access.readPlacement && env.session.can(.viewAnalytics)
                Section {
                    NavigationLink {
                        CampaignTestSendView(campaignID: campaignID, stepID: step.id, stepSavedAt: step.updatedAt)
                    } label: {
                        Label("Send a test of this step", systemImage: "paperplane")
                    }
                    .disabled(dirty)
                    NavigationLink {
                        PlacementStepTestView(prefill: PlacementPrefill(campaignID: campaignID, stepID: step.id, savedAt: step.updatedAt))
                    } label: {
                        Label("Test inbox placement", systemImage: "tray.and.arrow.down")
                    }
                    .disabled(dirty || !placementReadable)
                } header: {
                    Text("Test")
                } footer: {
                    if dirty {
                        Text("Save your changes first. Tests send the saved email, not what's on screen.")
                    } else {
                        Text("A test sends this email to one address. A placement test sends it to seed inboxes to see whether it lands in the inbox, a tab or spam. Both ask before sending."
                             + (placementReadable ? "" : " Placement tests need permission to view analytics."))
                    }
                }
            }
            if let step, step.isEmail, CampaignReviewAccess(session: env.session).readLeads {
                Section {
                    NavigationLink("Review this email for each lead") {
                        CampaignReviewView(campaignID: campaignID, stepID: step.id)
                    }
                    // Review renders the saved copy, so unsaved edits would not be what it shows.
                    .disabled(dirty)
                } footer: {
                    Text(dirty ? "Save your changes first. Review shows the saved copy as each lead gets it."
                         : "Read this email as each lead gets it, approve leads and write AI copy.")
                }
            }
            if let step, editable(step) {
                Section {
                    WorkspaceButton("Delete step", destructive: true, confirmation: "Delete this step and its attachments? Paths pointing to it will stop here.") {
                        try await delete(step)
                    }
                }
            }
        }
        .onChange(of: kind) { _, value in
            if value == step?.stepKind { draft["action"] = baseline["action"] }
            else if value == "wait" { draft["action"] = .object(["type": .string("wait"), "wait_minutes": .integer(60)]) }
            else if value == "action" && access.restricted { draft["action"] = .object(["type": .string("end")]) }
            else { draft["action"] = nil }
        }
        .onAppear {
            if let parent = snapshot.first(where: { $0.id == from }), !editable(parent) { from = "" }
        }
        // One dismissal: the alert's binding closes the editor once, whichever way the alert goes.
        .alert(outcome?.title ?? "", isPresented: Binding(
            get: { outcome != nil }, set: { if !$0 { outcome = nil; dismiss() } }
        )) {
            Button("Return to sequence", role: .cancel) {}
        } message: { Text(outcome?.message ?? "") }
    }

    /// Steps a new one may follow: no routes yet, and ones this member may change.
    private var parents: [CampaignStep] { snapshot.filter { $0.acceptsFollowUp && editable($0) } }

    private var confirmation: String? {
        guard step != nil else { return nil }
        if baseline.object("conditions") != draft.object("conditions") {
            return "Change where contacts go after this step? Contacts already past it keep their path."
        }
        return nil
    }

    /// Whether this member may change a step of this kind: manage access, and only email, wait or end when restricted.
    private func editable(kind: String, actionType: String) -> Bool {
        access.editSteps && (!access.restricted || kind != "action" || CampaignAccess.scopedStepActions.contains(actionType))
    }

    private func editable(_ step: CampaignStep) -> Bool { editable(kind: step.stepKind, actionType: step.action?.type ?? "") }

    private func editable(row: WorkspaceDocument) -> Bool {
        editable(kind: row.text("kind", "email"), actionType: row.object("action").text("type"))
    }

    private static let denied = WorkspaceIssue("Your access doesn't let you change this step, so nothing was saved.")
    private static let changed = WorkspaceIssue("This step changed while you were editing. Go back and reopen it to see the latest version.")

    /// The campaign's steps as the server has them now, in sequence order.
    private func readSteps() async throws -> [WorkspaceDocument] {
        let rows: [WorkspaceDocument] = try await env.api.get(path)
        return rows.sorted { $0.int("position") < $1.int("position") }
    }

    /// Every check reads live access, so a fresh-sign-in rerun is held to the access it has then.
    private func save() async throws {
        var body = draft
        if kind == "email" { body.removeValue(forKey: "action") }
        guard editable(kind: kind, actionType: body.object("action").text("type")) else { throw Self.denied }
        if let step { try await update(step, body) } else { try await create(body) }
        await store.load(env.api, campaignID: campaignID)
    }

    private func update(_ step: CampaignStep, _ body: WorkspaceDocument) async throws {
        guard editable(step) else { throw Self.denied }
        let current = try await readSteps()
        guard let fresh = current.first(where: { $0.recordID == step.id }), sameStamp(fresh, step) else { throw Self.changed }
        guard editable(row: fresh), editable(kind: kind, actionType: body.object("action").text("type")) else { throw Self.denied }
        let changes = body.filter { baseline[$0.key] != $0.value }
        // Routes are replaced whole, so they go out only over the exact tree this editor opened.
        if changes["conditions"] != nil {
            guard let original = step.storedRouting, Self.routing(fresh["conditions"]) == original else { throw Self.changed }
        }
        guard !changes.isEmpty else { return }
        let answer: WorkspaceValue = try await env.api.change(.patch, "\(path)/\(step.id)", changes)
        guard answer.record.recordID == step.id else {
            await store.load(env.api, campaignID: campaignID)
            throw WorkspaceIssue("The server's answer didn't name this step, so the save can't be confirmed. The sequence was reloaded; check it before saving again.")
        }
    }

    private func create(_ body: WorkspaceDocument) async throws {
        guard !createUnresolved else {
            throw WorkspaceIssue("An earlier attempt to add this step has no confirmed result. Check the sequence before adding it again.")
        }
        if let createdID {
            // A rerun after the link asked for a fresh sign-in: the step exists, so only the link is tried again.
            try await link(createdID)
            return
        }
        let current = try await readSteps()
        guard editable(kind: kind, actionType: body.object("action").text("type")) else { throw Self.denied }
        guard current.map(\.recordID) == snapshot.map(\.id) else {
            throw WorkspaceIssue("The sequence changed. Reopen it before adding this step.")
        }
        if !from.isEmpty, parentRow(in: current) == nil {
            throw WorkspaceIssue("The step you chose to connect after changed or now has routes. Reopen the sequence before adding this step.")
        }
        let key = createKey.flatMap { $0.body == body ? $0.key : nil } ?? UUID().uuidString
        createKey = (body, key)
        let answer: WorkspaceValue
        do {
            answer = try await env.api.request(.post, path, bodyData: try APIClient.encoder.encode(body), idempotencyKey: key)
        } catch let error where Self.refused(error) {
            // Refused, so nothing was created; a rerun of this same body reuses the key.
            throw error
        } catch {
            try await unresolved("Adding the step ended without a clear answer, so it may or may not have been added.")
        }
        createKey = nil
        let id = answer.record.recordID
        let after = try? await readSteps()
        guard UUID(uuidString: id) != nil, !current.contains(where: { $0.recordID == id }),
              let after, after.contains(where: { $0.recordID == id }) else {
            try await unresolved("The server's answer didn't confirm which step was added.")
        }
        createdID = id
        if !from.isEmpty { try await link(id) }
    }

    /// Connects the new step after the chosen one, only while that is still the exact row reviewed with no routes.
    private func link(_ id: String) async throws {
        let title = draft.text("name", "The new step")
        guard let current = try? await readSteps(), current.contains(where: { $0.recordID == id }),
              current.map(\.recordID).filter({ $0 != id }) == snapshot.map(\.id),
              let parent = parentRow(in: current) else {
            try await partial("Step added without a connection",
                              "\(title) was added but not connected, because the step you chose to follow changed or couldn't be read. Open that step and add a route to it if you still want one.")
        }
        var conditions = Self.routing(parent["conditions"]) ?? [:]
        conditions["branches"] = .records([["branch_id": .string(UUID().uuidString.lowercased()), "target_step_id": .string(id)]])
        let answer: WorkspaceValue
        do {
            answer = try await env.api.change(.patch, "\(path)/\(from)", ["conditions": .object(conditions)])
        } catch let error as APIError where error.code == "reauth_required" {
            // Nothing changed; the rerun after signing in links this same step and creates nothing.
            throw error
        } catch {
            if Self.refused(error) {
                try await partial("Step added without a connection",
                                  "\(title) was added but not connected. \(error.localizedDescription) Open the previous step and add a route to it.")
            }
            try await partial("Connection not confirmed",
                              "\(title) was added. Connecting it after the previous step ended without a clear answer, so it may or may not be connected. Check that step's routes before changing them.")
        }
        guard answer.record.recordID == from else {
            try await partial("Connection not confirmed",
                              "\(title) was added. The answer to connecting it didn't name the previous step, so check that step's routes before changing them.")
        }
    }

    /// The chosen predecessor if it is still the exact row reviewed: same version, position and routes, none yet, and changeable here.
    private func parentRow(in current: [WorkspaceDocument]) -> WorkspaceDocument? {
        guard let opened = snapshot.first(where: { $0.id == from }),
              let fresh = current.first(where: { $0.recordID == from }),
              sameStamp(fresh, opened), fresh.int("position") == (opened.position ?? 0),
              let routing = Self.routing(fresh["conditions"]), routing == opened.storedRouting,
              [nil, .null, .array([])].contains(routing["branches"]),
              !["end", "switch"].contains(fresh.object("action").text("type")), editable(row: fresh) else { return nil }
        return fresh
    }

    /// A create with no readable outcome: nothing more is created or connected from here.
    private func unresolved(_ reason: String) async throws -> Never {
        createUnresolved = true
        await store.load(env.api, campaignID: campaignID)
        outcome = Outcome(title: "Couldn't confirm the new step",
                          message: "\(reason) Nothing was connected. Check the sequence for it before adding the step again.")
        throw CancellationError()
    }

    /// The step exists but its link did not land as asked; the editor never creates it again.
    private func partial(_ title: String, _ message: String) async throws -> Never {
        createUnresolved = true
        await store.load(env.api, campaignID: campaignID)
        outcome = Outcome(title: title, message: message)
        throw CancellationError()
    }

    private func delete(_ step: CampaignStep) async throws {
        guard editable(step) else { throw Self.denied }
        let current = try await readSteps()
        if let fresh = current.first(where: { $0.recordID == step.id }) {
            guard sameStamp(fresh, step) else { throw Self.changed }
            guard editable(row: fresh) else { throw Self.denied }
            do {
                try await env.api.change(.delete, "\(path)/\(step.id)")
            } catch let APIError.server(status, _) where status == 404 {
                // Already gone, which is what was asked for.
            }
        }
        await store.load(env.api, campaignID: campaignID)
        dismiss()
    }

    /// An answer refusing the request, so it changed nothing.
    fileprivate static func refused(_ error: Error) -> Bool {
        switch error as? APIError {
        case .server(let status, _)?: return (400..<500).contains(status) && status != 408
        case .unauthorized?, .rateLimited?, .notConfigured?: return true
        default: return false
        }
    }

    /// A stored routing value as a tree: null or absent is the empty tree, anything but an object is unreadable.
    private static func routing(_ value: WorkspaceValue?) -> WorkspaceDocument? {
        switch value {
        case nil, .null?: return [:]
        case .object(let tree)?: return tree
        default: return nil
        }
    }

    /// Same version when the server's stamp parses to the step's stamp, to the second.
    private func sameStamp(_ fresh: WorkspaceDocument, _ step: CampaignStep) -> Bool {
        let raw = fresh.text("updated_at")
        guard let mine = step.updatedAt else { return true }
        let parsed = (try? Date(raw, strategy: .iso8601)) ?? Self.fractional.date(from: raw)
        guard let parsed else { return false }
        return abs(parsed.timeIntervalSince(mine)) < 0.002
    }

    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

/// Subject and body for a campaign step or a personalized email, on the shared native editor.
struct CampaignCopyFields: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var data: WorkspaceDocument
    var campaignID: String?
    var stepID: String?
    var supportsCode = true
    var subjectNeeded = true
    @State private var catalog = CampaignFieldCatalog()
    @State private var sample: WorkspaceDocument = [:]
    @State private var preview: WorkspaceDocument?
    @State private var height: CGFloat = 110
    @State private var aiBlock: AIBlockEdit?
    @State private var writing = false
    @State private var customField = ""
    @State private var fallback = ""
    @State private var blockIssue: String?

    private struct AIBlockEdit: Identifiable {
        var variable: CampaignAIVariable
        var isNew: Bool
        var id: String { variable.id }
    }

    /// The sizes `PUT …/leads/:id/emails/:step` accepts, held for every step body.
    private static let htmlLimit = 524_288

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var insertions: [EmailEditorInsertion] { CampaignVariables.insertions(custom: catalog.custom, body: true) }
    private var subjectFields: [EmailEditorInsertion] { CampaignVariables.insertions(custom: catalog.custom, body: false) }
    private var blocks: [CampaignAIVariable] { CampaignAIVariable.blocks(in: data.text("body_html")) }

    var body: some View {
        Section {
            TextField(subjectNeeded ? "Subject" : "Subject (optional in a thread)", text: $data.string("subject"))
            Menu("Insert a field in the subject", systemImage: "textformat") {
                ForEach(subjectFields) { field in
                    Button(field.label) { data["subject"] = .string(data.text("subject") + field.token) }
                }
                if !blocks.isEmpty {
                    Section("AI blocks") {
                        ForEach(blocks.filter(\.readable), id: \.id) { block in
                            Button(block.label) {
                                data["subject"] = .string(data.text("subject") + block.token)
                            }
                        }
                    }
                }
            }
            NativeEmailEditor(
                plain: $data.string("body_plain"), html: $data.string("body_html"),
                code: supportsCode ? $data.flag("body_code") : nil,
                title: "Body", insertions: insertions,
                showLibrary: access.imageLibrary, isEditable: true, htmlLimit: Self.htmlLimit,
                toPlain: { EmailPlainText.outreach(html: $0) },
                ai: access.useAI ? EmailEditorAI(mergeFields: true) : nil,
                blocks: access.useAI ? editorBlocks : nil
            )
        } header: {
            Text("Email")
        } footer: {
            Text(access.useAI
                 ? "Fields fill in per contact when the email is sent. A field with a fallback uses it when the contact has no value. Insert an AI block from the editor's insert menu to place it where the cursor is. Select words and choose Edit with AI, or use the wand to write at the cursor."
                 : "Fields fill in per contact when the email is sent. A field with a fallback uses it when the contact has no value.")
        }
        Section("Personalize") {
            HStack {
                TextField("Field name", text: $customField)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Fallback", text: $fallback)
            }
            if CampaignVariables.shadowed(customField) {
                Text("A standard field with this name wins over the custom field.").font(.footnote).foregroundStyle(WTheme.warning)
            }
            Button("Add field with fallback to body", systemImage: "plus") {
                appendToBody(CampaignVariables.token(customField, fallback: fallback))
                customField = ""
                fallback = ""
            }
            .disabled(CampaignVariables.token(customField).isEmpty)
            if access.useAI {
                Button("Add an AI block at the end", systemImage: "sparkles") {
                    aiBlock = AIBlockEdit(variable: CampaignAIVariable(), isNew: true)
                }
                ForEach(blocks, id: \.id) { block in
                    Button {
                        aiBlock = AIBlockEdit(variable: block, isNew: false)
                    } label: {
                        LabeledContent(block.label, value: block.readable ? "Edit" : "Remove")
                    }
                    .swipeActions {
                        Button("Remove", role: .destructive) { remove(block) }
                    }
                }
                if let blockIssue {
                    Text(blockIssue).font(.footnote).foregroundStyle(WTheme.negative)
                }
                ForEach(strayTokens, id: \.self) { token in
                    Button(role: .destructive) { strip(token) } label: {
                        LabeledContent {
                            Text("Remove")
                        } label: {
                            Text("Marker with no AI block")
                            Text("\(token) would send as text. Remove it, then insert a new block.")
                        }
                    }
                }
                Button("Write with AI", systemImage: "wand.and.stars") { writing = true }
            } else if !blocks.isEmpty {
                ForEach(blocks, id: \.id) { block in
                    LabeledContent(block.label, value: "AI")
                }
            }
        }
        .task(id: env.session.currentOrgID) {
            await catalog.load(env.api, org: env.session.currentOrgID, allowed: access.customFields)
        }
        .sheet(item: $aiBlock) { edit in
            CampaignAIVariableSheet(variable: edit.variable, fields: CampaignVariables.insertions(custom: catalog.custom, body: false),
                                    isNew: edit.isNew, context: context(for: edit.variable, isNew: edit.isNew),
                                    onRemove: edit.isNew ? nil : { remove(edit.variable) }) { updated in
                if edit.isNew {
                    insert(updated)
                } else {
                    replace(updated)
                }
            }
        }
        .sheet(isPresented: $writing) {
            CampaignAIWriteSheet(currentBody: currentPlain, subjectNeeded: subjectNeeded) { subject, body in
                if !subject.isEmpty { data["subject"] = .string(subject) }
                data["body_plain"] = .string(body)
                data["body_html"] = .string(CampaignHTML.paragraphs(body))
            }
        }
        CopyReviewSection(
            input: .effective(data, subjectSent: subjectNeeded),
            applySubject: subjectNeeded ? { data["subject"] = .string($0) } : nil,
            subjectNote: subjectNeeded ? nil : "This email replies in the thread, so it goes out under the conversation's subject and the check reads the body only."
        )
        if access.preview {
            Section {
                if env.session.can(.viewContacts) {
                    WorkspaceSelection(title: "Contact", source: .contacts, selected: $sample.singleID("contact_id"))
                }
                WorkspaceSelection(title: "Sender", source: .mailboxes, selected: $sample.singleID("account_id"))
                WorkspaceButton("Render preview", symbol: "eye") {
                    var fields = data.only(["subject", "body_plain", "body_html"])
                    if let campaignID { fields["campaign_id"] = .string(campaignID) }
                    if let stepID { fields["step_id"] = .string(stepID) }
                    fields.merge(sample) { _, value in value }
                    preview = try await env.api.post("campaign-template-preview", body: fields)
                }
                if let preview {
                    Text(sample.text("contact_id").isEmpty ? "Rendered for a sample contact." : "Rendered for the contact you chose.")
                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    WorkspaceFacts(record: preview, keys: ["errors", "unresolved", "subject"])
                    UniboxWebView(html: preview["body_html"]?.text, plain: preview["body_plain"]?.text, height: $height, isPreview: true)
                        .frame(height: height)
                    ForEach(preview.rows("attachments"), id: \.recordID) { file in
                        Label(file.text("filename"), systemImage: "paperclip")
                    }
                    if !blocks.isEmpty {
                        Text("AI blocks show as their markers here; they are written per contact at send time.")
                            .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                }
            } header: {
                Text("Preview")
            } footer: {
                Text("A render of this draft on the server, not a copy of mail that was sent. It runs no AI and charges nothing.")
            }
            .onChange(of: data) { preview = nil }
            .onChange(of: sample) { preview = nil }
        }
    }

    private var currentPlain: String {
        let plain = data.text("body_plain")
        return plain.trimmedField.isEmpty ? EmailPlainText.outreach(html: data.text("body_html")) : plain
    }

    /// Around the block in the plain text the send path reads; a new block at the end follows the whole body.
    private func context(for block: CampaignAIVariable, isNew: Bool) -> (before: String, after: String)? {
        if let found = CampaignAIVariable.context(around: block.token, in: currentPlain) { return found }
        guard isNew else { return nil }
        return CampaignAIVariable.context(around: block.token, in: currentPlain + "\n\n" + block.token)
    }

    private func appendToBody(_ token: String) {
        guard !token.isEmpty else { return }
        let html = data.text("body_html")
        if !html.trimmedField.isEmpty {
            data["body_html"] = .string(html + "<p>\(CampaignHTML.escape(token))</p>")
            if !data.text("body_plain").isEmpty { data["body_plain"] = .string(data.text("body_plain") + "\n\n" + token) }
        } else {
            let plain = data.text("body_plain")
            data["body_plain"] = .string(plain.isEmpty ? token : plain + " " + token)
        }
    }

    private func fits(_ html: String) -> Bool {
        guard html.utf8.count <= Self.htmlLimit else {
            blockIssue = "The body would pass 512 KB with this block, so it was not added."
            return false
        }
        blockIssue = nil
        return true
    }

    /// An AI block's config lives in the HTML, so a plain body gains an HTML version holding it.
    private func insert(_ block: CampaignAIVariable) {
        var html = data.text("body_html")
        let plain = data.text("body_plain")
        if html.trimmedField.isEmpty { html = plain.trimmedField.isEmpty ? "" : CampaignHTML.paragraphs(plain) }
        let next = html + "<p>\(block.span)</p>"
        guard fits(next) else { return }
        data["body_html"] = .string(next)
        if !plain.isEmpty { data["body_plain"] = .string(plain + "\n\n" + block.token) }
    }

    /// AI blocks are built in their sheet and inserted whole on finish, so no unconfigured token enters the body.
    private var editorBlocks: EmailEditorBlocks {
        let fields = subjectFields
        return EmailEditorBlocks(title: "AI block", symbol: "sparkles", sheet: { request, finish in
            let existing = request.existing.flatMap { CampaignAIVariable.blocks(in: $0).first }
            let around: (before: String, after: String)? = request.before.isEmpty && request.after.isEmpty ? nil : (request.before, request.after)
            return AnyView(CampaignAIVariableSheet(variable: existing ?? CampaignAIVariable(), fields: fields, isNew: existing == nil,
                                                   context: around, onRemove: nil) { updated in
                if let raw = request.existing { finish(updated.updating(in: raw)) } else { finish(updated.span) }
            })
        }, plainToken: { raw in CampaignAIVariable.blocks(in: raw).first.map(\.token) })
    }

    /// `[[ai:…]]` markers with no configured block behind them, which would send as literal text.
    private var strayTokens: [String] {
        let html = data.text("body_html")
        let text = html + "\n" + data.text("body_plain") + "\n" + data.text("subject")
        guard let regex = try? NSRegularExpression(pattern: #"\[\[ai:([A-Za-z0-9_-]{1,64})\]\]"#) else { return [] }
        let ns = text as NSString
        var out: [String] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let id = ns.substring(with: match.range(at: 1))
            let token = ns.substring(with: match.range)
            if CampaignAIVariable.element(id, in: html) == nil, !out.contains(token) { out.append(token) }
        }
        return out
    }

    private func strip(_ token: String) {
        for key in ["body_html", "body_plain", "subject"] where data.text(key).contains(token) {
            data[key] = .string(data.text(key).replacingOccurrences(of: token, with: ""))
        }
    }

    private func replace(_ block: CampaignAIVariable) {
        guard let html = block.updating(in: data.text("body_html")) else { return }
        data["body_html"] = .string(html)
    }

    private func remove(_ block: CampaignAIVariable) {
        data["body_html"] = .string(block.removing(from: data.text("body_html")))
        for key in ["body_plain", "subject"] where data.text(key).contains(block.token) {
            data[key] = .string(data.text(key).replacingOccurrences(of: block.token, with: ""))
        }
    }
}

struct CampaignStepOrder: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let store: CampaignStepsStore
    var detail: CampaignDetailStore?
    /// The order reviewed when this opened; a save goes out only over exactly this order.
    private let opened: [CampaignStep]
    @State private var steps: [CampaignStep]

    init(campaignID: String, store: CampaignStepsStore, detail: CampaignDetailStore? = nil) {
        self.campaignID = campaignID
        self.store = store
        self.detail = detail
        opened = store.steps
        _steps = State(initialValue: store.steps)
    }

    private var access: CampaignAccess { CampaignAccess(session: env.session) }

    /// The lock as last read; the save checks the server's own answer again.
    private var block: String? { detail?.campaign.reorderBlock(opened) }

    /// The sequence was refreshed to another set or order since this opened.
    private var stale: Bool { store.steps.map(\.id) != opened.map(\.id) }

    /// A reorder rewrites every step's routes, so a restricted member needs every step in reach.
    private func allowed(_ rows: [CampaignStep]) -> Bool {
        access.editSteps && (!access.restricted || rows.allSatisfy(\.scopeEditable))
    }

    var body: some View {
        WorkspaceEditor("Reorder steps", valid: allowed(opened) && block == nil && !stale && steps.map(\.id) != opened.map(\.id), save: save) {
            if stale {
                Section {
                    Label("The sequence changed since you opened this. Go back and reopen it to reorder the latest steps.",
                          systemImage: "arrow.triangle.2.circlepath")
                        .font(.footnote)
                }
            }
            if let block {
                Section {
                    Label(block, systemImage: "lock").font(.footnote)
                }
            }
            Section {
                ForEach(steps) { step in
                    WorkspaceRow(StepMeta.title(step), step.subject ?? "", symbol: StepMeta.icon(step))
                }
                .onMove { if block == nil { steps.move(fromOffsets: $0, toOffset: $1) } }
                .moveDisabled(block != nil)
            } footer: {
                Text("Drag to change the order. The delay at each position stays in place. Only straight sequences that haven’t sent can be reordered.")
            }
        }
        .environment(\.editMode, .constant(.active))
    }

    private func read() async throws -> [CampaignStep] {
        let rows: [CampaignStep] = try await env.api.get("campaigns/\(campaignID)/steps")
        return rows.sorted { ($0.position ?? 0) < ($1.position ?? 0) }
    }

    /// Every check reads live access, so a fresh-sign-in rerun is held to the access it has then.
    private func save() async throws {
        let target = steps.map(\.id)
        let denied = WorkspaceIssue("Your access doesn't let you reorder these steps, so nothing was changed.")
        guard allowed(opened) else { throw denied }
        let current = try await read()
        guard current.map(\.id) == opened.map(\.id) else {
            throw WorkspaceIssue("Steps were added, removed or moved meanwhile. Reopen the sequence and reorder again.")
        }
        // The lock, status and connections as the server has them now, not as this screen was opened.
        let fresh: Campaign = try await env.api.get("campaigns/\(campaignID)")
        guard fresh.id == campaignID else { throw WorkspaceIssue("The campaign couldn't be confirmed, so nothing was changed.") }
        if let reason = fresh.reorderBlock(current) { throw WorkspaceIssue(reason) }
        guard allowed(current) else { throw denied }
        let answer: WorkspaceValue
        do {
            answer = try await env.api.change(.patch, "campaigns/\(campaignID)/steps/reorder", ["step_ids": .strings(target)])
        } catch let error where CampaignStepEditor.refused(error) {
            throw error
        } catch {
            // No clear answer: the order as now saved decides.
            guard let after = try? await read(), after.map(\.id) == target else {
                await store.load(env.api, campaignID: campaignID)
                throw WorkspaceIssue("Reordering ended without a clear answer and the new order isn't confirmed. The sequence was reloaded; check it before reordering again.")
            }
            await store.load(env.api, campaignID: campaignID)
            return
        }
        // The answer is the new first step; anything else is confirmed with a read.
        if answer.record.recordID != target.first || answer.record.int("position") != 1 {
            guard let after = try? await read(), after.map(\.id) == target else {
                await store.load(env.api, campaignID: campaignID)
                throw WorkspaceIssue("The new order couldn't be confirmed. The sequence was reloaded; check it before reordering again.")
            }
        }
        await store.load(env.api, campaignID: campaignID)
    }
}

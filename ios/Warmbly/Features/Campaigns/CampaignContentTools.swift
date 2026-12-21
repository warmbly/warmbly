import SwiftUI

// MARK: - Variables

/// Merge fields a campaign email can carry, mirroring web/src/lib/templateVars.ts.
enum CampaignVariables {
    static let contact: [EmailEditorInsertion] = [
        EmailEditorInsertion("First name", token: "{{.FirstName}}"),
        EmailEditorInsertion("Last name", token: "{{.LastName}}"),
        EmailEditorInsertion("Email", token: "{{.Email}}"),
        EmailEditorInsertion("Company", token: "{{.Company}}"),
        EmailEditorInsertion("Phone", token: "{{.Phone}}"),
    ]

    static let sender: [EmailEditorInsertion] = [
        EmailEditorInsertion("Sender name", token: "{{.Sender.Name}}"),
        EmailEditorInsertion("Sender first name", token: "{{.Sender.FirstName}}"),
        EmailEditorInsertion("Sender last name", token: "{{.Sender.LastName}}"),
        EmailEditorInsertion("Sender email", token: "{{.Sender.Email}}"),
        EmailEditorInsertion("Sender signature", token: "{{.Sender.SignatureHTML}}"),
    ]

    static let unsubscribe = EmailEditorInsertion("Unsubscribe link", token: "{{.UnsubscribeLink}}")

    private static let standardKeys: Set<String> = ["sender", "firstname", "lastname", "email", "company", "phone"]

    /// `{{.Key}}`, with an optional `| default "..."` the renderer falls back to.
    static func token(_ key: String, fallback: String = "") -> String {
        let clean = key.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")).trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return "" }
        let safe = fallback.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\"", with: "'")
        return safe.isEmpty ? "{{.\(clean)}}" : "{{.\(clean) | default \"\(safe)\"}}"
    }

    /// A custom field named like a standard one is shadowed by it on the server.
    static func shadowed(_ key: String) -> Bool { standardKeys.contains(key.lowercased()) }

    static func insertions(custom: [String], body: Bool) -> [EmailEditorInsertion] {
        let fields = custom.filter { !shadowed($0) }.map { EmailEditorInsertion($0, token: token($0)) }
        return contact + fields + (body ? sender + [unsubscribe] : sender)
    }
}

/// Custom field keys for the variable menus, read once per workspace.
@MainActor
@Observable
final class CampaignFieldCatalog {
    private(set) var custom: [String] = []
    private var loadedOrg: String?

    func load(_ api: APIClient, org: String?, allowed: Bool) async {
        guard allowed else { custom = []; loadedOrg = nil; return }
        guard loadedOrg != org else { return }
        if let response: WorkspaceValue = try? await api.get("contacts/custom-fields") {
            let rows = response.record["data"]
            custom = (rows?.strings ?? []).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            loadedOrg = org
        }
    }
}

// MARK: - AI variables

/// A per-recipient AI block (web aiVariables.ts): config inline in the HTML span, `[[ai:ID]]` in plain text and subjects.
struct CampaignAIVariable: Equatable {
    var id = UUID().uuidString.lowercased()
    var name = ""
    var prompt = ""
    var tone = ""
    var webSearch = false
    /// Config keys this build does not model, written back untouched.
    var extra: WorkspaceDocument = [:]
    /// False when the stored config could not be read; such a block can be removed, never rewritten.
    var readable = true

    var token: String { "[[ai:\(id)]]" }
    var label: String { name.trimmedField.isEmpty ? (readable ? "AI block" : "Unreadable AI block") : name }

    var config: String {
        var doc = extra
        doc["name"] = .string(name)
        // The research mode was retired; every block is written back as instant, as the web does.
        doc["mode"] = .string("instant")
        doc["prompt"] = .string(prompt)
        doc["tone"] = .string(tone)
        doc["web_search"] = .bool(webSearch)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return ((try? encoder.encode(doc)) ?? Data()).base64EncodedString()
    }

    var span: String {
        "<span data-ai-var=\"\(id)\" data-ai-config=\"\(config)\">\(token)</span>"
    }

    private static let modelled: Set<String> = ["name", "mode", "prompt", "tone", "web_search"]

    /// Every AI block in a body, read back from its config, in document order.
    static func blocks(in html: String) -> [CampaignAIVariable] {
        openings(in: html).map { tag, _ in
            let id = EmailHTMLTag.attribute("data-ai-var", in: tag) ?? ""
            guard let raw = EmailHTMLTag.attribute("data-ai-config", in: tag),
                  let data = Data(base64Encoded: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let doc = try? JSONDecoder().decode(WorkspaceDocument.self, from: data) else {
                return CampaignAIVariable(id: id, readable: false)
            }
            return CampaignAIVariable(id: id, name: doc.text("name"), prompt: doc.text("prompt"), tone: doc.text("tone"),
                                      webSearch: doc.flag("web_search"), extra: doc.filter { !modelled.contains($0.key) })
        }
    }

    /// Opening `<span … data-ai-var="…">` tags with their ranges.
    private static func openings(in html: String) -> [(String, Range<String.Index>)] {
        guard let regex = try? NSRegularExpression(pattern: #"<span\b[^>]*\bdata-ai-var\s*=[^>]*>"#, options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match in
            guard let range = Range(match.range, in: html) else { return nil }
            return (String(html[range]), range)
        }
    }

    /// The block's whole element: its opening tag through the `</span>` that follows its token.
    static func element(_ id: String, in html: String) -> (open: Range<String.Index>, whole: Range<String.Index>)? {
        guard let open = openings(in: html).first(where: { EmailHTMLTag.attribute("data-ai-var", in: $0.0) == id })?.1 else { return nil }
        let token = "[[ai:\(id)]]"
        let from = html[open.upperBound...].range(of: token).flatMap { found in
            // The token belongs to this span only when no other tag opens before it.
            html[open.upperBound..<found.lowerBound].contains("<span") ? nil : found.upperBound
        } ?? open.upperBound
        guard let close = html[from...].range(of: "</span>", options: .caseInsensitive) else { return nil }
        return (open, open.lowerBound..<close.upperBound)
    }

    /// The HTML with this block's config written into its existing opening tag; other attributes and content stay.
    func updating(in html: String) -> String? {
        guard readable, let open = Self.element(id, in: html)?.open else { return nil }
        let tag = EmailHTMLTag.setting("data-ai-config", to: config, in: String(html[open]))
        return html.replacingCharacters(in: open, with: tag)
    }

    /// The HTML without this block, and without the paragraph it alone filled.
    func removing(from html: String) -> String {
        guard let whole = Self.element(id, in: html)?.whole else { return html }
        var range = whole
        if html[..<range.lowerBound].hasSuffix("<p>"), html[range.upperBound...].hasPrefix("</p>") {
            range = html.index(range.lowerBound, offsetBy: -3)..<html.index(range.upperBound, offsetBy: 4)
        }
        return html.replacingCharacters(in: range, with: "")
    }

    /// Surrounding plain text as `aiVarSurrounding` frames it: other blocks blanked, 600 characters either side.
    static func context(around token: String, in plain: String) -> (before: String, after: String)? {
        guard let found = plain.range(of: token) else { return nil }
        func clean(_ text: Substring) -> String {
            text.replacingOccurrences(of: #"\[\[ai:[^\]]*\]\]"#, with: "…", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let before = clean(plain[..<found.lowerBound])
        let after = clean(plain[found.upperBound...])
        return (before.count > 600 ? "…" + String(before.suffix(600)) : before,
                after.count > 600 ? String(after.prefix(600)) + "…" : after)
    }

    static let tones: [(String, String)] = [
        ("", "Default"), ("friendly", "Friendly"), ("professional", "Professional"),
        ("casual", "Casual"), ("concise", "Concise"), ("persuasive", "Persuasive"),
    ]
}

enum CampaignHTML {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Plain text as paragraphs, so an AI block can sit in a body that had no HTML yet.
    static func paragraphs(_ plain: String) -> String {
        plain.components(separatedBy: "\n\n").map { block in
            "<p>" + escape(block).replacingOccurrences(of: "\n", with: "<br>") + "</p>"
        }.joined()
    }
}

/// Explains what an AI run costs before it runs.
struct CampaignAICostNote: View {
    @Environment(AppEnvironment.self) private var env
    var research = false
    var body: some View {
        if let note = WorkspaceAICost.charge(env.session.aiMetered, research
              ? "each run uses the workspace's AI balance."
              : "each preview or draft uses a small amount of the workspace's AI balance, and sending uses it again per recipient for AI blocks.") {
            Label(note, systemImage: "sparkles")
                .font(.footnote)
                .foregroundStyle(WTheme.inkSecondary)
        }
    }
}

private func creditLine(_ result: WorkspaceDocument, metered: Bool?) -> String {
    var parts: [String] = []
    if !result.text("model").isEmpty { parts.append(result.text("model")) }
    if let tokens = Int(result.text("tokens_used")), tokens > 0 { parts.append("\(tokens.formatted()) tokens") }
    parts += WorkspaceAICost.reported(metered, charged: Double(result.text("charged_usd")), balance: Double(result.text("balance_usd")))
    return parts.joined(separator: " · ")
}

/// One paid AI request per purpose with its exact bytes, key and first send time, so an unchanged retry gets that run's answer; bound to its context.
@MainActor
@Observable
final class CampaignAIRun {
    enum Purpose: CaseIterable {
        case copyAnalysis, variablePreview, writer, emailAssist
    }

    /// Who, where and under which sign-in the kept request was sent.
    struct Scope: Equatable {
        let userID: String
        let orgID: String
        let origin: String
        let identity: Int
    }

    /// The request that may have run: exactly what went out, and under whom.
    struct Pending {
        let path: String
        let body: Data
        let key: String
        let scope: Scope
        let started: Date
    }

    /// What the member can do about a kept request, read for the request on screen now.
    enum Standing: Equatable {
        /// The same bytes with a live key: retrying asks for that run's answer.
        case replay(SendAttempt.Outcome)
        /// The request changed since; restoring it, or a confirmed new run, are the ways on.
        case changed
        /// Retrying can no longer ask the server: no answer exists, the key lapsed or the sign-in changed.
        case unanswerable
        /// Kept for another workspace or server; it can only be checked there.
        case elsewhere
    }

    /// What the member chose, fixed when chosen; a later record never widens it.
    enum Choice: Equatable {
        /// A new run, confirmed with its cost.
        case fresh
        /// The kept request with this key, unchanged.
        case retry(String)
        /// Drop the kept request with this key, then run anew.
        case startOver(String)
    }

    /// One chosen run; a fresh-sign-in rerun of it continues only the key it first sent.
    @MainActor
    final class Dispatch {
        let choice: Choice
        fileprivate(set) var key: String?
        init(_ choice: Choice) { self.choice = choice }

        /// The key this send must go out under, when it continues or retries one.
        fileprivate var required: String? {
            if let key { return key }
            if case let .retry(kept) = choice { return kept }
            return nil
        }
    }

    private static var records: [Purpose: CampaignAIRun] = [:]

    static func at(_ purpose: Purpose) -> CampaignAIRun {
        if let known = records[purpose] { return known }
        let made = CampaignAIRun()
        records[purpose] = made
        return made
    }

    /// Sign-out: kept bytes and keys belong to the sign-in that ended, including records a screen or call still holds.
    static func clearAll() {
        for run in records.values {
            run.retired = true
            run.forget()
        }
        records = [:]
    }

    @ObservationIgnored private var attempt = SendAttempt()
    @ObservationIgnored private var inFlight = false
    /// Cleared at sign-out; nothing sent or answered through it is recorded again.
    @ObservationIgnored private var retired = false
    private(set) var pending: Pending?
    /// The kept request's sign-in is gone; only a confirmed new run moves on.
    private(set) var identityLost = false
    /// Bumped on every recorded outcome so views redraw.
    private(set) var revision = 0

    private func forget() {
        attempt.startOver()
        pending = nil
        identityLost = false
        revision += 1
    }

    /// The kept request's standing for `owner` and the request on screen; nil when nothing may have run.
    func standing(for owner: WorkspaceOwner?, path: String, body: Data?) -> Standing? {
        _ = revision
        guard !retired, let pending, let owner, attempt.mayHaveSent, pending.scope.userID == owner.userID else { return nil }
        if pending.scope.orgID != owner.orgID || pending.scope.origin != APIClient.originKey() { return .elsewhere }
        if identityLost || attempt.outcomeUnknown || !SendAttempt.keyIsLive(since: pending.started) { return .unanswerable }
        guard pending.path == path, pending.body == body else { return .changed }
        return .replay(attempt.lastOutcome ?? .retrySafe)
    }

    /// Sends under the action's owner; nil means no answer and the run is kept, and a re-auth rerun continues only its first key.
    func send(_ api: APIClient, _ path: String, body: Data, dispatch: Dispatch, timeout: TimeInterval) async throws -> WorkspaceValue? {
        guard !retired else { throw RequestScopeError.signedOut }
        guard let owner = WorkspaceContext.owner else { throw RequestScopeError.workspaceUnconfirmed }
        // Held from before the first await, so two sends never interleave on one record.
        guard !inFlight else { throw CampaignAIRunError.waiting }
        inFlight = true
        defer { inFlight = false }
        let identity: Int
        if let bound = WorkspaceContext.identity { identity = bound } else { identity = await api.identity }
        guard !retired else { throw RequestScopeError.signedOut }
        let here = Scope(userID: owner.userID, orgID: owner.orgID, origin: APIClient.originKey(), identity: identity)
        if let first = dispatch.key {
            // A fresh-sign-in rerun: only the request already sent under that key, for the same sign-in.
            guard let kept = pending, kept.key == first, kept.path == path, kept.body == body, kept.scope == here,
                  SendAttempt.keyIsLive(since: kept.started) else { throw CampaignAIRunError.stale }
        } else {
            switch dispatch.choice {
            case .fresh:
                break
            case let .retry(key):
                guard let kept = pending, kept.key == key, kept.path == path, kept.body == body, attempt.mayHaveSent,
                      SendAttempt.keyIsLive(since: kept.started) else { throw CampaignAIRunError.stale }
            case let .startOver(key):
                guard pending?.key == key else { throw CampaignAIRunError.stale }
                forget()
            }
        }
        if let kept = pending, kept.scope != here {
            if kept.scope.userID != here.userID || !attempt.mayHaveSent {
                // Another member, or nothing that may have run: nothing carries over.
                forget()
            } else {
                if kept.scope.orgID == here.orgID, kept.scope.origin == here.origin {
                    identityLost = true
                    revision += 1
                }
                throw CampaignAIRunError.earlierMayHaveRun
            }
        }
        let prepared: SendAttempt.Prepared
        do {
            prepared = try attempt.prepare(path, body: body)
        } catch {
            revision += 1
            throw CampaignAIRunError.earlierMayHaveRun
        }
        // A retry or rerun goes out under its own key or not at all.
        if let expected = dispatch.required, prepared.key != expected {
            throw CampaignAIRunError.stale
        }
        if pending?.key != prepared.key {
            pending = Pending(path: prepared.path, body: prepared.body, key: prepared.key, scope: here, started: Date())
        }
        dispatch.key = prepared.key
        let value: WorkspaceValue
        do {
            value = try await api.request(.post, prepared.path, bodyData: prepared.body,
                                          idempotencyKey: prepared.key, timeout: timeout)
        } catch {
            // Signed out meanwhile: the cleared record takes nothing from this outcome.
            if retired { throw RequestScopeError.signedOut }
            if (error as? APIError)?.code == "ai_not_configured" {
                // The handler's own refusal before any work; the next run takes a new key.
                forget()
                throw error
            }
            _ = attempt.failed(error)
            revision += 1
            // Refused before the server acted on this key: the error is the member's to see (fresh sign-in included).
            if SendAttempt.classify(error) == .notSent { throw Self.refusal(error) }
            return nil
        }
        if retired { throw RequestScopeError.signedOut }
        attempt.succeeded()
        pending = nil
        identityLost = false
        revision += 1
        return value
    }

    /// Said when a run answered in a shape this build can't read: it is settled, never offered as a retry.
    static func unreadable(_ noun: String, metered: Bool?) -> WorkspaceIssue {
        WorkspaceIssue(WorkspaceAICost.join("The \(noun) finished, but its answer couldn’t be read, so nothing here changed.",
                                            WorkspaceAICost.charge(metered, "it may have used the AI balance.")))
    }

    /// The refusal a member can act on, with the balance case worded for a read-only billing view.
    static func refusal(_ error: Error) -> Error {
        if case let .server(status, _) = error as? APIError, status == 402 {
            return WorkspaceIssue("The workspace’s AI balance is too low, so nothing ran and nothing was charged. A workspace owner can add funds.")
        }
        return error
    }

    /// Deterministic bytes, so an unchanged request matches its kept key.
    static func encoded(_ doc: WorkspaceDocument) -> Data? {
        try? SendAttempt.encode(doc)
    }
}

enum CampaignAIRunError: LocalizedError {
    case earlierMayHaveRun
    case waiting
    /// The kept run this choice was made for was settled or replaced since.
    case stale

    var errorDescription: String? {
        switch self {
        case .earlierMayHaveRun: "An earlier AI run may already have finished, so nothing was sent. Choose Start over to run it again."
        case .waiting: "An earlier AI run is still waiting for its answer."
        case .stale: "The earlier AI run this was for has changed since, so nothing was sent. Check the request and choose again."
        }
    }
}

/// The note shown while a paid run may have finished without its answer reaching this device.
struct CampaignAIUncertainNote: View {
    @Environment(AppEnvironment.self) private var env
    let run: CampaignAIRun
    let standing: CampaignAIRun.Standing
    /// Called "run" in this flow's words, such as "analysis" or "sample".
    var noun = "AI run"
    /// Runs the member's choice: a retry of, or a start over from, the kept key it was made for.
    let choose: (CampaignAIRun.Choice) -> Void
    /// The kept key the open Start over dialog was asked about.
    @State private var startKey: String?

    private var metered: Bool? { env.session.aiMetered }

    /// A cost sentence stated when metered, qualified when unknown, absent when known unmetered.
    private func cost(_ clause: String) -> String {
        WorkspaceAICost.charge(metered, clause).map { " " + $0 } ?? ""
    }

    private var lines: (String, String) {
        let may = "It may have finished." + cost("it may also have been charged once.")
        switch standing {
        case .replay(.processing):
            return ("The server was still working on the \(noun).", "Retry the same request in a moment to get its answer.")
        case .replay:
            return ("The \(noun) didn’t come back.", may + " Retrying sends the same request with the same key, so the server answers for that run rather than starting another while it still remembers it.")
        case .changed:
            return ("An earlier \(noun) didn’t come back.", may + " You’ve changed the request since. Change it back to ask for that run’s answer, or start over." + cost("a new run is charged again."))
        case .unanswerable:
            return ("Warmbly can’t tell whether the earlier \(noun) finished.",
                    "Retrying can no longer ask the server about it." + cost("check the workspace’s AI usage before running again, since a new run is charged again."))
        case .elsewhere:
            return ("An earlier \(noun) in another workspace or server didn’t come back.", "It can only be checked there. Starting over here is a new run." + cost("it has its own charge."))
        }
    }

    var body: some View {
        let (title, detail) = lines
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(detail).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        } icon: {
            Image(systemName: "questionmark.circle.fill").foregroundStyle(WTheme.warning)
        }
        // Frozen as drawn, so a tap never acts on a record replaced since.
        let key = run.pending?.key
        if case .replay = standing, let key {
            Button("Retry the same request", systemImage: "arrow.clockwise") { choose(.retry(key)) }
        }
        Button("Start over…", systemImage: "arrow.uturn.backward") { startKey = key }
            .disabled(key == nil)
            .confirmationDialog("Start a new \(noun)?", isPresented: Binding(get: { startKey != nil }, set: { if !$0 { startKey = nil } }),
                                titleVisibility: .visible, presenting: startKey) { asked in
                Button("Start a new \(noun)") { choose(.startOver(asked)) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The earlier \(noun) may already have finished. A new one runs again." + cost("the earlier one may have been charged, and the new one is charged again."))
            }
    }
}


/// Builds or edits one AI block, with a preview written for the text around it.
struct CampaignAIVariableSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State var variable: CampaignAIVariable
    let fields: [EmailEditorInsertion]
    let isNew: Bool
    /// The email text around the block as the send path will read it; nil when the plain version does not hold it.
    var context: (before: String, after: String)?
    var onRemove: (() -> Void)?
    let commit: (CampaignAIVariable) -> Void
    @State private var contact: [String] = []
    @State private var preview: (signature: Data, result: WorkspaceDocument)?
    @State private var confirmRun = false
    @State private var confirmRemove = false
    @State private var action = WorkspaceAction()
    private let run = CampaignAIRun.at(.variablePreview)

    private static let promptLimit = 8000
    private static let path = "generation/ai-variable"

    private var promptTooLong: Bool { variable.prompt.trimmedField.utf8.count > Self.promptLimit }

    private var request: WorkspaceDocument {
        var body: WorkspaceDocument = [
            "mode": .string("instant"), "prompt": .string(variable.prompt.trimmedField),
            "tone": .string(variable.tone), "web_search": .bool(variable.webSearch),
            "context_before": .string(context?.before ?? ""), "context_after": .string(context?.after ?? ""),
        ]
        if let id = contact.first, env.session.can(.viewContacts) { body["contact_id"] = .string(id) }
        return body
    }

    private var ownerKey: String {
        "\(env.session.user?.id ?? "")|\(env.session.currentOrgID ?? "")|\(APIClient.originKey())"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name, such as opener", text: $variable.name)
                    TextField("For each recipient, write…", text: $variable.prompt, axis: .vertical)
                        .lineLimit(4...10)
                    if promptTooLong {
                        Text("Instructions can be up to 8,000 bytes.").font(.footnote).foregroundStyle(WTheme.negative)
                    }
                    Menu("Insert a field", systemImage: "person.text.rectangle") {
                        ForEach(fields) { field in
                            Button(field.label) { variable.prompt += field.token }
                        }
                    }
                    Picker("Tone", selection: $variable.tone) {
                        ForEach(CampaignAIVariable.tones, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    Toggle("Web search", isOn: $variable.webSearch)
                } footer: {
                    Text("Fields in the instruction fill in per contact before the AI writes. The block is replaced by what it writes when each email is sent. Web search looks the contact up first and is billed when it finds something.")
                }
                previewSection
                if !isNew, let onRemove {
                    Section {
                        Button("Remove this block", systemImage: "trash", role: .destructive) { confirmRemove = true }
                            .confirmationDialog("Remove this AI block?", isPresented: $confirmRemove, titleVisibility: .visible) {
                                Button("Remove", role: .destructive) {
                                    onRemove()
                                    dismiss()
                                }
                                Button("Keep", role: .cancel) {}
                            } message: { Text("It comes out of the body, the plain text and the subject. Nothing is saved until you save the step.") }
                    }
                }
            }
            .navigationTitle(isNew ? "AI block" : "Edit AI block")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Insert" : "Update") {
                        commit(variable)
                        dismiss()
                    }
                    .disabled(variable.prompt.trimmedField.isEmpty || promptTooLong || !variable.readable)
                }
            }
            .confirmationDialog("Write a sample with AI?", isPresented: $confirmRun, titleVisibility: .visible) {
                Button("Write sample") { runPreview() }
                Button("Cancel", role: .cancel) {}
            } message: { Text(WorkspaceAICost.confirm(env.session.aiMetered, "this uses the workspace's AI balance, by the tokens it uses plus any web search.")) }
            .onChange(of: ownerKey) {
                // The kept run stays with its own owner; only this screen's answers are cleared.
                action.abandon()
                preview = nil
                contact = []
            }
            .workspaceAction(action)
        }
    }

    @ViewBuilder private var previewSection: some View {
        let signature = CampaignAIRun.encoded(request)
        let standing = run.standing(for: env.session.workspaceOwner, path: Self.path, body: signature)
        Section {
            if env.session.can(.viewContacts) {
                WorkspaceSelection(title: "Contact", source: .contacts, selected: $contact)
            }
            Text(contact.isEmpty || !env.session.can(.viewContacts)
                 ? "Written for the sample contact, Alex Rivera at Acme Inc."
                 : "Written for the contact you chose, from their saved fields.")
                .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            if context == nil {
                Text("This block isn’t in the plain-text version yet, so the sample is written without the email around it.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            if let standing {
                CampaignAIUncertainNote(run: run, standing: standing, noun: "sample") { runPreview($0) }
                    .disabled(action.busy)
            }
            Button(preview == nil ? "Write a sample" : "Write another sample", systemImage: "sparkles") { confirmRun = true }
                .disabled(variable.prompt.trimmedField.isEmpty || promptTooLong || action.busy || standing != nil)
            if action.busy {
                HStack(spacing: 8) { ProgressView(); Text("Writing a sample…").foregroundStyle(WTheme.inkSecondary) }
            }
            CampaignAICostNote()
            if let preview {
                if preview.signature != signature {
                    Label("The block or contact changed since this sample.", systemImage: "clock.arrow.circlepath")
                        .font(.footnote).foregroundStyle(WTheme.info)
                }
                let text = preview.result.text("text")
                if text.isEmpty {
                    Text(env.session.aiMetered == false ? "The instruction rendered empty for this contact, so nothing was written." : "The instruction rendered empty for this contact, so nothing was written or charged.").foregroundStyle(WTheme.inkSecondary)
                } else {
                    sample(text).textSelection(.enabled)
                }
                let credits = creditLine(preview.result, metered: env.session.aiMetered)
                if !credits.isEmpty { Text(credits).font(.footnote).foregroundStyle(WTheme.inkTertiary) }
            }
        } header: {
            Text("Sample")
        } footer: {
            Text("A sample of what this block might write. Each recipient gets their own text when the email is sent, so it will not match word for word. The text around it shows fields as written.")
        }
    }

    /// The whole passage with the written fragment marked, so it reads in place.
    private func sample(_ text: String) -> Text {
        var fragment = AttributedString(text)
        fragment.backgroundColor = WTheme.accentSoft
        fragment.foregroundColor = WTheme.ink
        guard let context, !(context.before.isEmpty && context.after.isEmpty) else { return Text(fragment) }
        var whole = AttributedString(context.before.isEmpty ? "" : context.before + " ")
        whole.foregroundColor = WTheme.inkSecondary
        var tail = AttributedString(context.after.isEmpty ? "" : " " + context.after)
        tail.foregroundColor = WTheme.inkSecondary
        whole.append(fragment)
        whole.append(tail)
        return Text(whole)
    }

    /// Sends the request on screen as the member chose it: a confirmed new run, or a retry or start over of one kept key.
    private func runPreview(_ choice: CampaignAIRun.Choice = .fresh) {
        guard !variable.prompt.trimmedField.isEmpty, !promptTooLong, let data = CampaignAIRun.encoded(request) else { return }
        let api = env.api
        let run = run
        let metered = env.session.aiMetered
        let dispatch = CampaignAIRun.Dispatch(choice)
        action.run({
            guard let value = try await run.send(api, Self.path, body: data, dispatch: dispatch, timeout: 60) else { return }
            // The server always answers a string, empty when the instruction rendered empty.
            guard case .string = value.record["text"] else { throw CampaignAIRun.unreadable("sample", metered: metered) }
            preview = (data, value.record)
        }, in: env.session.currentOrgID, announce: false)
    }
}

/// Drafts a step's copy with AI, or rewrites the current body by instruction.
struct CampaignAIWriteSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let currentBody: String
    let subjectNeeded: Bool
    /// Hands back (subject, body); an empty subject leaves the current one.
    let apply: (String, String) -> Void

    private enum Mode: String, CaseIterable, Identifiable {
        case write, edit
        var id: String { rawValue }
    }

    @State private var mode: Mode = .write
    @State private var prompt = ""
    @State private var tone = ""
    @State private var result: WorkspaceDocument?
    @State private var confirmRun = false
    @State private var action = WorkspaceAction()
    private let run = CampaignAIRun.at(.writer)

    /// `writeMaxPromptLen` (bytes) and `editMaxTextLen`/`editMaxInstructionLen` (characters) on the server.
    private var limitIssue: String? {
        if mode == .write { return askText.utf8.count > 8000 ? "Keep the request under 8,000 bytes." : nil }
        if currentBody.count > 8000 { return "The current body is over 8,000 characters, which is more than a rewrite takes." }
        if prompt.trimmedField.count > 2000 { return "Keep the instruction under 2,000 characters." }
        return nil
    }

    private var askText: String {
        subjectNeeded ? prompt + "\n\nStart with a line \"Subject: ...\", then the email body." : prompt
    }

    private var request: (path: String, body: WorkspaceDocument) {
        if mode == .write { return ("generation/write", ["tone": .string(tone), "prompt": .string(askText)]) }
        return ("generation/edit", ["tone": .string(tone), "text": .string(currentBody), "instruction": .string(prompt)])
    }

    var body: some View {
        NavigationStack {
            Form {
                if !currentBody.trimmedField.isEmpty {
                    Picker("Mode", selection: $mode) {
                        Text("Draft new copy").tag(Mode.write)
                        Text("Rewrite current").tag(Mode.edit)
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    TextField(mode == .write ? "Who it's for and what to ask" : "How should it change? For example: shorter, warmer",
                              text: $prompt, axis: .vertical)
                        .lineLimit(3...8)
                    Picker("Tone", selection: $tone) {
                        ForEach(CampaignAIVariable.tones, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    if let limitIssue { Text(limitIssue).font(.footnote).foregroundStyle(WTheme.negative) }
                    let standing = run.standing(for: env.session.workspaceOwner, path: request.path, body: CampaignAIRun.encoded(request.body))
                    if let standing {
                        CampaignAIUncertainNote(run: run, standing: standing, noun: "AI draft") { execute($0) }
                            .disabled(action.busy)
                    }
                    Button(mode == .write ? "Draft" : "Rewrite", systemImage: "sparkles") { confirmRun = true }
                        .disabled(prompt.trimmedField.isEmpty || limitIssue != nil || action.busy || standing != nil)
                } footer: { CampaignAICostNote(research: true) }
                if let result {
                    Section {
                        Text(result.text("text")).textSelection(.enabled)
                        let credits = creditLine(result, metered: env.session.aiMetered)
                        if !credits.isEmpty { Text(credits).font(.footnote).foregroundStyle(WTheme.inkTertiary) }
                        Button("Use this copy") {
                            let (subject, body) = split(result.text("text"))
                            apply(subject, body)
                            dismiss()
                        }
                        .disabled(result.text("text").trimmedField.isEmpty)
                    } header: { Text("Result") } footer: {
                        Text("Using it replaces the current body, including its formatting, images and AI blocks. Nothing is saved until you save.")
                    }
                }
            }
            .navigationTitle("Write with AI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .confirmationDialog("Run the AI writer?", isPresented: $confirmRun, titleVisibility: .visible) {
                Button(mode == .write ? "Draft" : "Rewrite") { execute() }
                Button("Cancel", role: .cancel) {}
            } message: { Text(WorkspaceAICost.confirm(env.session.aiMetered, "this uses the workspace's AI balance.") + " Your current copy only changes when you choose Use this copy.") }
            .onChange(of: env.session.currentOrgID) {
                // The kept run stays with its own owner; only this screen's answer is cleared.
                action.abandon()
                result = nil
            }
            .workspaceAction(action)
        }
    }

    /// Sends the request on screen as the member chose it: a confirmed new run, or a retry or start over of one kept key.
    private func execute(_ choice: CampaignAIRun.Choice = .fresh) {
        guard limitIssue == nil, !prompt.trimmedField.isEmpty else { return }
        let (path, document) = request
        guard let data = CampaignAIRun.encoded(document) else { return }
        let api = env.api
        let run = run
        let metered = env.session.aiMetered
        let dispatch = CampaignAIRun.Dispatch(choice)
        action.run({
            guard let value = try await run.send(api, path, body: data, dispatch: dispatch, timeout: 90) else { return }
            guard case .string = value.record["text"] else { throw CampaignAIRun.unreadable("draft", metered: metered) }
            result = value.record
        }, in: env.session.currentOrgID, announce: false)
    }

    /// Takes a leading "Subject:" line off a draft.
    private func split(_ text: String) -> (String, String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode == .write, subjectNeeded, trimmed.lowercased().hasPrefix("subject:") else { return ("", trimmed) }
        let lines = trimmed.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let subject = lines[0].dropFirst("subject:".count).trimmingCharacters(in: .whitespaces)
        let body = lines.count > 1 ? String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (subject, body)
    }
}

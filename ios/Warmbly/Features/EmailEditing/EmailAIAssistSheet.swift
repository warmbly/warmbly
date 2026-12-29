import SwiftUI

/// AI writes at the caret or rewrites the selection, shown beside the original; runs only from its button after the cost is confirmed.
struct EmailAIAssistSheet: View {
    let passage: EmailAIPassage
    let mergeFields: Bool
    /// Whether the editor still holds the text this passage was taken from.
    let isCurrent: () -> Bool
    /// Lands the answer in the editor; false when the text moved on and nothing changed.
    let apply: (EmailAIProposal) -> Bool

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var instruction = ""
    @State private var tone = ""
    @State private var preset: String?
    @State private var refining = false
    @State private var refinement = ""
    @State private var answer: Answer?
    @State private var pending: Request?
    @State private var last: Request?
    @State private var notice: String?
    @State private var action = WorkspaceAction()
    private let run = CampaignAIRun.at(.emailAssist)

    private struct Answer {
        let proposal: EmailAIProposal
        let record: WorkspaceDocument
        /// Who and where it was written; it is never inserted for anyone else.
        let owner: String
    }

    private struct Request: Equatable {
        let path: String
        let body: WorkspaceDocument
        let title: String
    }

    private struct Preset: Identifiable {
        let id: String
        let label: String
        let symbol: String
        let instruction: String
    }

    /// The web's quick actions (AIEditPopover), word for word, so both clients ask the same.
    private static let presets: [Preset] = [
        Preset(id: "improve", label: "Improve", symbol: "wand.and.stars",
               instruction: "Improve the writing: clearer, smoother, better flow. Keep the meaning and roughly the same length."),
        Preset(id: "shorten", label: "Shorter", symbol: "minus", instruction: "Make this more concise. Cut filler and keep the meaning."),
        Preset(id: "expand", label: "Expand", symbol: "plus", instruction: "Expand this slightly with more substance and specificity. No fluff."),
        Preset(id: "grammar", label: "Fix grammar", symbol: "textformat.abc",
               instruction: "Fix spelling, grammar, and punctuation only. Change nothing else."),
        Preset(id: "friendlier", label: "Friendlier", symbol: "face.smiling", instruction: "Make the tone warmer and friendlier without getting sappy."),
        Preset(id: "formal", label: "More formal", symbol: "briefcase", instruction: "Make the tone more professional and polished."),
    ]

    private var allowed: Bool { env.session.canAct(.manageCampaigns) && env.session.can(.useAI) }
    private var owner: String { "\(env.session.user?.id ?? "")|\(env.session.currentOrgID ?? "")|\(APIClient.originKey())" }
    private var rewriting: Bool { passage.intent == .rewrite }

    var body: some View {
        NavigationStack {
            Form {
                passageSection
                if let answer, answer.owner == owner {
                    compareSection(answer)
                } else {
                    askSection
                }
            }
            .navigationTitle(rewriting ? "Edit with AI" : "Write with AI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(answer == nil ? "Cancel" : "Discard") { dismiss() }
                }
            }
            .confirmationDialog("Run the AI writer?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                                titleVisibility: .visible, presenting: pending) { request in
                Button(request.title) { execute(request) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(WorkspaceAICost.confirm(env.session.aiMetered, "this uses the workspace's AI balance.") + " The email only changes when you choose to \(rewriting ? "replace the selection" : "insert the text"), and you can undo it.")
            }
            .onChange(of: owner) {
                action.abandon()
                // The kept run stays with its own owner; only this screen's answer is cleared.
                answer = nil
                refining = false
            }
            .workspaceAction(action)
        }
        .presentationDetents([.medium, .large])
        // A paid answer is only thrown away by Discard, never by a stray swipe.
        .interactiveDismissDisabled(action.busy || answer != nil)
    }

    // MARK: Sections

    private var passageSection: some View {
        Section {
            if rewriting {
                Text(passage.text).font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary).lineLimit(8).textSelection(.enabled)
                if passage.widened {
                    note("The selection was widened so it doesn't cut through a field or an AI block.", symbol: "arrow.left.and.right")
                }
                if !passage.blocks.isEmpty {
                    note("AI blocks travel as their markers and come back as the same blocks.", symbol: "sparkles")
                }
            } else if passage.context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Writes at the start of the email.").font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary)
            } else {
                Text("…" + String(passage.context.suffix(240))).font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary).lineLimit(5)
            }
        } header: {
            Text(rewriting ? "Selected text" : "At the cursor, after")
        }
    }

    @ViewBuilder
    private var askSection: some View {
        if !allowed {
            Section { note("Your role can't use AI writing in this workspace.", symbol: "lock") }
        } else {
            if rewriting {
                Section("Quick edits") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
                        ForEach(Self.presets) { item in
                            Button {
                                preset = item.id
                                instruction = item.instruction
                            } label: {
                                Label(item.label, systemImage: item.symbol)
                                    .font(.system(size: 14, weight: .medium))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(preset == item.id ? WTheme.accentSoft : Color(uiColor: .tertiarySystemFill),
                                                in: RoundedRectangle(cornerRadius: 10))
                                    .foregroundStyle(preset == item.id ? WTheme.accentDeep : WTheme.ink)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(preset == item.id ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 4)
                }
            } else if !passage.context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    Button("Continue writing", systemImage: "text.append") {
                        preset = "continue"
                        instruction = EmailAIPassages.continueInstruction
                    }
                    .frame(minHeight: 44)
                }
            }
            Section {
                TextField(rewriting ? "How should it change?" : "What should it write?", text: Binding(get: { instruction }, set: {
                    instruction = $0
                    if $0 != presetInstruction { preset = nil }
                }), axis: .vertical)
                .lineLimit(2...6)
                Picker("Tone", selection: $tone) {
                    ForEach(CampaignAIVariable.tones, id: \.0) { Text($0.1).tag($0.0) }
                }
                if let issue = issue(for: request), !issue.isEmpty { Text(issue).font(.footnote).foregroundStyle(WTheme.negative) }
                uncertain(current: request)
                Button(rewriting ? "Rewrite" : "Write", systemImage: "sparkles") { ask(request) }
                    .frame(minHeight: 44)
                    .disabled(issue(for: request) != nil || action.busy || kept(request) != nil)
            } footer: {
                Text(WorkspaceAICost.join("Nothing in the email changes until you review the answer.", WorkspaceAICost.charge(env.session.aiMetered, "each run uses the workspace's AI balance.")))
            }
        }
    }

    private func compareSection(_ answer: Answer) -> some View {
        let proposal = answer.proposal
        let stale = !isCurrent()
        return Group {
            Section("Original") {
                Text(rewriting ? passage.text : "Nothing yet. The answer is inserted at the cursor.")
                    .font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary).textSelection(.enabled)
            }
            Section {
                Text(proposal.plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "No text" : proposal.plain)
                    .font(.system(size: 14)).foregroundStyle(WTheme.ink).textSelection(.enabled)
                let credits = Self.credits(answer.record, metered: env.session.aiMetered)
                if !credits.isEmpty { Text(credits).font(.footnote).foregroundStyle(WTheme.inkTertiary) }
                ForEach(proposal.notes, id: \.self) { note($0, symbol: "exclamationmark.triangle") }
                if proposal.unchanged { note("The answer is the same as the selection.", symbol: "equal") }
                if let refusal = proposal.refusal { note(refusal, symbol: "xmark.octagon") }
                if stale { note("The email changed since you asked, so this can't be placed. Discard it and ask again.", symbol: "clock.arrow.circlepath") }
                if !allowed { note("Your role can't use AI writing in this workspace any more.", symbol: "lock") }
                if let notice { note(notice, symbol: "info.circle") }
                Button(rewriting ? "Replace selection" : "Insert at cursor", systemImage: "checkmark") { insert(proposal) }
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
                    .disabled(stale || !allowed || proposal.refusal != nil || proposal.unchanged)
            } header: {
                Text("Proposed")
            } footer: {
                Text("\(rewriting ? "Replacing" : "Inserting") changes only this passage. Formatting, fields, links and images elsewhere stay as written, and Undo takes it back.")
            }
            if allowed, !stale {
                Section {
                    if refining {
                        TextField("How should the answer change?", text: $refinement, axis: .vertical).lineLimit(2...5)
                        if let issue = issue(for: refineRequest(proposal)), !issue.isEmpty { Text(issue).font(.footnote).foregroundStyle(WTheme.negative) }
                        Button("Refine", systemImage: "sparkles") { ask(refineRequest(proposal)) }
                            .frame(minHeight: 44)
                            .disabled(issue(for: refineRequest(proposal)) != nil || action.busy || kept(nil) != nil)
                    } else {
                        Button("Refine this answer", systemImage: "text.badge.plus") { refining = true }.frame(minHeight: 44)
                    }
                    if let last {
                        Button("Try again", systemImage: "arrow.clockwise") { ask(last) }
                            .frame(minHeight: 44)
                            .disabled(action.busy || kept(nil) != nil)
                    }
                    uncertain(current: last)
                } footer: {
                    Text(env.session.aiMetered == false ? "Each refinement or new try is a new run." : "Each refinement or new try is a new run with its own charge.")
                }
            }
        }
    }

    /// The kept run's standing against `current`; nil when nothing may have run.
    private func kept(_ current: Request?) -> CampaignAIRun.Standing? {
        run.standing(for: env.session.workspaceOwner, path: current?.path ?? "", body: current.flatMap { CampaignAIRun.encoded($0.body) })
    }

    /// An unanswered run; Retry resends that same request, and only while `current` is still it.
    @ViewBuilder
    private func uncertain(current: Request?) -> some View {
        if let standing = kept(current) {
            // A retry is checked against the kept bytes before it goes out, so `request` never stands in for a changed one.
            CampaignAIUncertainNote(run: run, standing: standing) { execute(current ?? request, $0) }
                .disabled(action.busy)
        }
    }

    private var presetInstruction: String? {
        guard let preset else { return nil }
        return Self.presets.first { $0.id == preset }?.instruction ?? EmailAIPassages.continueInstruction
    }

    private func note(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.footnote).foregroundStyle(WTheme.inkSecondary)
    }

    // MARK: Requests

    private var request: Request {
        let ask = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if rewriting {
            return Request(path: "generation/edit", body: [
                "text": .string(passage.text), "instruction": .string(ask), "context": .string(passage.context), "tone": .string(tone),
            ], title: "Rewrite")
        }
        let prompt = (try? EmailAIPassages.writePrompt(ask, passage: passage, mergeFields: mergeFields).get()) ?? ""
        return Request(path: "generation/write", body: ["prompt": .string(prompt), "tone": .string(tone)], title: "Write")
    }

    private func refineRequest(_ proposal: EmailAIProposal) -> Request {
        Request(path: "generation/edit", body: [
            "text": .string(proposal.plain.trimmingCharacters(in: .whitespacesAndNewlines)),
            "instruction": .string(refinement.trimmingCharacters(in: .whitespacesAndNewlines)),
            "context": .string(passage.context), "tone": .string(tone),
        ], title: "Refine")
    }

    /// The server's own limits, checked before anything is sent.
    private func issue(for request: Request) -> String? {
        if request.path == "generation/write" {
            let ask = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            if ask.isEmpty { return "" }
            if case let .failure(refusal) = EmailAIPassages.writePrompt(ask, passage: passage, mergeFields: mergeFields) { return refusal.message }
            return nil
        }
        let ask = request.body.text("instruction")
        let text = request.body.text("text")
        if ask.isEmpty || text.isEmpty { return "" }
        if ask.unicodeScalars.count > EmailAIPassages.instructionLimit { return "Keep the instruction under 2,000 characters." }
        if text.unicodeScalars.count > EmailAIPassages.textLimit { return "The passage is over the 8,000 characters a rewrite takes." }
        return nil
    }

    private func ask(_ request: Request) {
        guard allowed, issue(for: request) == nil, !action.busy else { return }
        pending = request
    }

    /// Sends the request as the member chose it: a confirmed new run, or a retry or start over of one kept key.
    private func execute(_ request: Request, _ choice: CampaignAIRun.Choice = .fresh) {
        guard allowed, issue(for: request) == nil, let data = CampaignAIRun.encoded(request.body) else { return }
        let owner = owner
        let api = env.api
        let run = run
        let passage = passage
        let metered = env.session.aiMetered
        let dispatch = CampaignAIRun.Dispatch(choice)
        let previous = last
        action.run({
            last = request
            notice = nil
            let value: WorkspaceValue?
            do {
                value = try await run.send(api, request.path, body: data, dispatch: dispatch, timeout: 90)
            } catch {
                // Nothing went out, so Try again keeps pointing at the request it did.
                if dispatch.key == nil { last = previous }
                throw error
            }
            guard let value else { return }
            let record = value.record
            guard case .string = record["text"] else { throw CampaignAIRun.unreadable("AI run", metered: metered) }
            answer = Answer(proposal: EmailAIPassages.proposal(record.text("text"), for: passage, original: passage.text),
                            record: record, owner: owner)
            refining = false
            refinement = ""
        }, in: env.session.currentOrgID, announce: false)
    }

    private func insert(_ proposal: EmailAIProposal) {
        guard allowed, proposal.refusal == nil, !proposal.unchanged else { return }
        if apply(proposal) {
            dismiss()
        } else {
            notice = "The email changed since you asked, so nothing was inserted."
        }
    }

    private static func credits(_ result: WorkspaceDocument, metered: Bool?) -> String {
        var parts: [String] = []
        if !result.text("model").isEmpty { parts.append(result.text("model")) }
        if let tokens = Int(result.text("tokens_used")), tokens > 0 { parts.append("\(tokens.formatted()) tokens") }
        parts += WorkspaceAICost.reported(metered, charged: Double(result.text("charged_usd")), balance: nil)
        return parts.joined(separator: " · ")
    }
}

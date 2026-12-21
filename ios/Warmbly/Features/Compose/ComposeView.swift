import SwiftUI
import UIKit

/// New-email composer, the iOS port of the web compose window. Sends through
/// `POST /v1/unibox/compose` (instant, smart, or scheduled) with backend auto
/// mailbox selection by default; the From picker shows every mailbox scored
/// against the recipient. The draft autosaves as a per-user working copy
/// (close keeps the draft, send deletes it), and the AI bar produces grounded
/// drafts that can come back as a clarifying question instead of a pitch.
struct ComposeView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Resumed draft; nil starts a fresh window.
    var draft: ComposeDraft?
    /// Called after a successful send with the snapshot of what went out, so
    /// the caller can toast/refresh and offer undo-with-restore.
    var onSent: (ComposeSendResponse, ComposeDraftPayload) -> Void

    @State private var store: ComposeStore
    @State private var to: [String]
    @State private var toText = ""
    @State private var cc: [String]
    @State private var ccText = ""
    @State private var bcc: [String]
    @State private var bccText = ""
    @State private var subject: String
    @State private var messageBody: String
    /// The HTML part; nil while the body is plain text only (web parity: `ComposerBody.html`).
    @State private var bodyHTML: String?
    @State private var preDraftHTML: String?
    @State private var booking = ComposeBookingLink()
    @State private var showSeedPicker = false
    /// The seed addresses the last "Add to To" put in To, for its Undo.
    @State private var seedUndo: [String]?
    @State private var confirmPlainMode = false
    @State private var confirmDiscard = false
    @State private var showTemplates = false
    @State private var showCcBcc: Bool
    /// Selected sender id; empty means Auto (backend picks the best mailbox).
    @State private var fromAccountID: String
    /// Tag scope for Auto: the backend picks among mailboxes carrying this
    /// tag. Session-only (not persisted with the draft), web parity.
    @State private var autoTagID: String?
    @State private var sendMode: UniboxSendMode = .instant
    @State private var scheduledAt = Date().addingTimeInterval(3600)
    @State private var showSchedulePicker = false
    @State private var showFromPicker = false
    /// Send succeeded: skip the close-flush so the deleted draft stays gone.
    @State private var sentOrDiscarded = false
    /// A close or discard waiting on the server.
    @State private var isClosing = false
    @State private var confirmUnsavedClose = false
    @State private var confirmUnresolvedSend = false
    @State private var confirmSendAgain = false
    /// A template with fields, waiting for the member to fill them in or insert it as written.
    @State private var fillTemplate: EmailTemplate?

    /// Grounded AI draft flow: request lifecycle, the clarifying-question
    /// phase, and the body snapshot restored on Discard/Retry.
    private enum AIDraftPhase { case idle, generating, question, review }
    @State private var draftPhase: AIDraftPhase = .idle
    @State private var draftStage = 0
    @State private var draftUsage: String?
    @State private var draftGrounding: String?
    @State private var pendingQuestion: String?
    @State private var questionAnswer = ""
    @State private var baseInstruction: String?
    @State private var preDraftBody: String?
    @State private var draftTask: Task<Void, Never>?
    @State private var adjustOpen = false
    @State private var adjustText = ""
    @State private var draftDonePulse = 0
    @FocusState private var answerFocused: Bool
    @FocusState private var adjustFocused: Bool

    /// Inline instruction bar (the "Tell AI what this email should do" field).
    @State private var aiBarVisible = false
    @State private var aiPrompt = ""
    @State private var isRewriting = false
    @State private var aiUndo: String?
    @State private var selection: TextSelection?
    @FocusState private var aiFocused: Bool

    /// Selection captured for a custom instruction ("Editing selection" mode);
    /// carries the body it was captured from so a stale range never slices.
    private struct EditingSelection {
        var range: Range<String.Index>
        var body: String
    }

    @State private var editingSelection: EditingSelection?

    /// History with the first recipient, frozen to the address it was opened for.
    private struct HistoryTarget: Identifiable {
        var address: String
        var id: String { address }
    }

    @State private var historyTarget: HistoryTarget?
    /// The plain body had focus when history opened, so it gets it back on return.
    @State private var refocusBody = false
    @FocusState private var bodyFocused: Bool

    init(draft: ComposeDraft? = nil, prefillTo: [String] = [], onSent: @escaping (ComposeSendResponse, ComposeDraftPayload) -> Void = { _, _ in }) {
        self.draft = draft
        self.onSent = onSent
        _store = State(initialValue: ComposeStore(draft: draft))
        _to = State(initialValue: draft?.to ?? prefillTo)
        _cc = State(initialValue: draft?.cc ?? [])
        _bcc = State(initialValue: draft?.bcc ?? [])
        _subject = State(initialValue: draft?.subject ?? "")
        _messageBody = State(initialValue: draft?.body ?? "")
        _bodyHTML = State(initialValue: draft?.bodyHTML.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 })
        _showCcBcc = State(initialValue: !(draft?.cc ?? []).isEmpty || !(draft?.bcc ?? []).isEmpty)
        _fromAccountID = State(initialValue: draft?.emailAccountID ?? "")
    }

    /// AI spends workspace credit, so it follows the action gate (off while a partner pauses the workspace).
    private var canAI: Bool { canWrite && env.session.canAct(.useAI) }
    /// `/generation/edit` also requires managing campaigns, and rewrites work on the plain body.
    private var canRewrite: Bool { canAI && !env.session.restricted && env.session.canAct(.manageCampaigns) && bodyHTML == nil }

    private var allTo: [String] { to + parse(toText) }
    private var allCc: [String] { cc + parse(ccText) }
    private var allBcc: [String] { bcc + parse(bccText) }

    /// First recipient; drives candidate scoring and AI grounding.
    private var primaryRecipient: String { allTo.first ?? "" }

    /// Compose, its drafts and its candidates are not on a restricted member's routes.
    private var canCompose: Bool { !env.session.restricted && env.session.can(.accessUnibox) }
    /// The workspace open now is the one this window was opened in.
    private var inOwnWorkspace: Bool { store.belongs(to: env.session.workspaceOwner) }
    /// Server writes from this window: sends, AI, and remote draft saves and deletes.
    private var canWrite: Bool { canCompose && inOwnWorkspace && ownerSignedIn && env.session.canAct(.accessUnibox) }
    /// The open workspace is this window's and its reseller paused it.
    private var partnerPaused: Bool { canCompose && inOwnWorkspace && ComposePause.partner(env.session) != nil }

    /// The first recipient as a bare address a history read can be scoped to.
    private var historyAddress: String? {
        guard canCompose, inOwnWorkspace else { return nil }
        return ComposeHistoryStore.scopedAddress(primaryRecipient)
    }

    private var canSend: Bool {
        canWrite
            && !allTo.isEmpty
            && !subject.trimmingCharacters(in: .whitespaces).isEmpty
            && composerBody.hasContent
            && !composerBody.blocksSend
            && !subjectTooLong
            && !store.isSending
            // A draft still typing in, or a rewrite on its way, would send half a body.
            && draftPhase != .generating
            && !isRewriting
    }

    /// The drafts endpoint keeps subjects up to 1,000 UTF-8 bytes.
    private var subjectTooLong: Bool { subject.utf8.count > ComposerBody.subjectByteLimit }

    /// The member still signed in as the one this window belongs to; a teardown by sign-out keeps nothing.
    private var ownerSignedIn: Bool {
        guard let owner = store.owner, let user = env.session.user else { return false }
        return user.id == owner.userID
    }

    /// The body as the web composer holds it; the plain part is synced while it matches the HTML.
    private var composerBody: ComposerBody {
        guard let html = bodyHTML else { return ComposerBody(plain: messageBody) }
        let text = messageBody.trimmingCharacters(in: .whitespacesAndNewlines)
        return ComposerBody(plain: messageBody, html: html, sync: text.isEmpty || text == EmailPlainText.outreach(html: html))
    }

    private func apply(_ next: ComposerBody) {
        messageBody = next.plain
        bodyHTML = next.html
    }

    private var htmlBinding: Binding<String> {
        Binding(get: { bodyHTML ?? "" }, set: { bodyHTML = $0 })
    }

    /// The image library is a workspace registry; a restricted member does not reach it.
    private var canUseImageLibrary: Bool { inOwnWorkspace && !env.session.restricted && env.session.can(.viewCampaigns) }
    /// Templates are a workspace registry a restricted member does not reach.
    private var canTemplates: Bool { inOwnWorkspace && !env.session.restricted && env.session.can(.viewCampaigns) }
    /// The booking link read for this window's workspace, while the member may still use it.
    private var bookingURL: String? {
        inOwnWorkspace ? booking.link(for: nil, session: env.session) : nil
    }
    /// The workspace's own seed inboxes may be added to To while this window's workspace is open and the member reads them.
    private var canSeeds: Bool {
        canCompose && inOwnWorkspace && ownerSignedIn && ComposeSeeds.allowed(env.session) && !store.isSending
    }
    /// The seeds the last add put in To that are still there.
    private var seedUndoLive: [String] {
        guard let seedUndo else { return [] }
        return seedUndo.filter { added in to.contains { $0.caseInsensitiveCompare(added) == .orderedSame } }
    }

    private var draftPayload: ComposeDraftPayload {
        ComposeDraftPayload(
            emailAccountID: fromAccountID,
            to: allTo,
            cc: allCc,
            bcc: allBcc,
            subject: subject,
            body: messageBody,
            bodyHTML: bodyHTML ?? ""
        )
    }

    var body: some View {
        withDraftSync
    }

    private var composeStack: some View {
        NavigationStack {
            VStack(spacing: 0) {
                fromRow
                hairline
                RecipientField(label: "To", addresses: $to, text: $toText) {
                    if canSeeds {
                        Button {
                            showSeedPicker = true
                        } label: {
                            Image(systemName: "tray.2")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add seed inboxes")
                        .accessibilityHint("Choose this workspace's seed inboxes to add to To")
                    }
                    if !showCcBcc {
                        Button {
                            withAnimation(.snappy) { showCcBcc = true }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                        }
                        .accessibilityLabel("Add Cc and Bcc")
                    }
                }
                hairline
                if showCcBcc {
                    RecipientField(label: "Cc", addresses: $cc, text: $ccText)
                    hairline
                    RecipientField(label: "Bcc", addresses: $bcc, text: $bccText)
                    hairline
                }
                TextField("Subject", text: $subject)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 46)
                hairline
                if store.owner != nil, !inOwnWorkspace {
                    workspaceBanner
                    hairline
                }
                if partnerPaused {
                    pauseBanner
                    hairline
                }
                if let suppression = store.suppression, !primaryRecipient.isEmpty,
                   store.candidatesAddress == primaryRecipient {
                    suppressionBanner(suppression)
                    hairline
                }
                if !unresolvedFields.isEmpty {
                    fieldsBanner
                    hairline
                }
                if sendMode != .instant {
                    scheduleBanner
                    hairline
                }
                if !seedUndoLive.isEmpty {
                    ComposeSeedAddedBanner(count: seedUndoLive.count) { undoSeeds() }
                    hairline
                }
                if let error = store.errorMessage {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(WTheme.negative)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    hairline
                }
                if let status = store.attempt.status {
                    // Unknown: only a new send is left, after confirming. Otherwise the unchanged retry asks for the first answer.
                    ComposeLimitBanner(text: status, actionTitle: store.attempt.outcomeUnknown ? "Send as new" : "Retry",
                                       action: { if store.attempt.outcomeUnknown { confirmSendAgain = true } else { requestSend() } })
                    hairline
                }
                if let problem = composerBody.limitProblem {
                    ComposeLimitBanner(text: problem, actionTitle: composerBody.overPlainLimit && !composerBody.tooLong ? "Use formatting" : nil) {
                        withAnimation(.snappy) { apply(composerBody.toHTML()) }
                    }
                    hairline
                }
                if subjectTooLong {
                    ComposeLimitBanner(text: "The subject is over 1,000 bytes, the most a draft keeps. Shorten it to send or save.", actionTitle: nil) {}
                    hairline
                }
                editor
            }
            .background(Color(.systemBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .safeAreaInset(edge: .bottom) { helperBar }
        }
    }

    private var withPresentation: some View {
        composeStack
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .interactiveDismissDisabled(store.isSending || isClosing)
            .sensoryFeedback(.impact(weight: .light), trigger: draftDonePulse)
    }

    private var withPickerSheets: some View {
        withPresentation
            .sheet(isPresented: $showSchedulePicker) {
                ComposeScheduleSheet(isPresented: $showSchedulePicker, scheduledAt: $scheduledAt) {
                    withAnimation(.snappy) { sendMode = .scheduled }
                }
            }
            .sheet(isPresented: $showFromPicker) {
                ComposeFromPicker(store: store, selection: $fromAccountID, autoTagID: $autoTagID)
            }
            .sheet(item: $historyTarget, onDismiss: {
                // Back to the same draft: the plain body takes focus again with its selection kept.
                if refocusBody, bodyHTML == nil { bodyFocused = true }
                refocusBody = false
            }) { target in
                ComposeHistorySheet(compose: store, address: target.address,
                                    displayName: historyDisplayName(target.address),
                                    affinity: historyAffinity(target.address))
            }
            .sheet(isPresented: $showTemplates) {
                UniboxTemplatePicker { template in applyTemplate(template) }
            }
            .sheet(isPresented: $showSeedPicker) {
                ComposeSeedPickerSheet(existing: allTo + allCc + allBcc,
                                       toCount: allTo.count,
                                       senderAddress: fromAccountID.isEmpty ? nil : selectedCandidate?.email,
                                       onAdd: addSeeds)
            }
            .onChange(of: canSeeds) {
                // Access, role or workspace changed under the picker: it closes without adding.
                if !canSeeds { showSeedPicker = false }
            }
    }

    private var withConfirmations: some View {
        withPickerSheets
            .sheet(item: $fillTemplate) { template in
                TemplateFieldsSheet(template: template, contact: matchedContact, render: { values in
                    try await store.renderTemplate(env.api, id: template.id, values: values)
                }, onInsert: { rendered in
                    insertTemplate(subject: rendered.subject, html: rendered.bodyHTML, plain: rendered.bodyPlain, name: template.name)
                }, onInsertUnfilled: {
                    insertTemplate(subject: template.subject, html: template.bodyHTML, plain: template.bodyPlain, name: template.name)
                })
            }
            .confirmationDialog("Discard this draft?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard draft", role: .destructive) { discardDraft() }
            } message: {
                Text("The saved copy is deleted. Nothing was sent.")
            }
            .confirmationDialog("Close without saving?", isPresented: $confirmUnsavedClose, titleVisibility: .visible) {
                Button("Close and keep on this device") { dismiss() }
                Button("Keep editing", role: .cancel) {}
            } message: {
                Text(partnerPaused
                     ? "This workspace is paused, so your latest changes weren't saved to Drafts. They stay in memory on this device (not on disk) and are saved the next time Drafts opens in this workspace after it resumes, until you sign out or the app quits."
                     : "Warmbly couldn't save your latest changes. They stay in memory on this device (not on disk) and are saved the next time Drafts opens in this workspace, until you sign out or the app quits.")
            }
            .confirmationDialog("Send with unfilled fields?", isPresented: $confirmUnresolvedSend, titleVisibility: .visible) {
                Button("Send as written") { Task { await send() } }
                Button("Keep editing", role: .cancel) {}
            } message: {
                Text("\(unresolvedFields.joined(separator: ", ")) will reach the recipient exactly as typed. Compose sends don't fill template fields.")
            }
            .confirmationDialog("Send this email again?", isPresented: $confirmSendAgain, titleVisibility: .visible) {
                Button("Send as a new email") {
                    store.sendAgainAnyway()
                    if unresolvedFields.isEmpty { Task { await send() } } else { confirmUnresolvedSend = true }
                }
                Button("Don't send", role: .cancel) {}
            } message: {
                Text(store.attempt.outcomeUnknown
                     ? "Warmbly couldn't confirm whether the last attempt went out. Check Sent first: if it did, the recipient gets this twice."
                     : "The last attempt may already have gone out, and this email changed since. Sending it now is a new email: if the first went out, the recipient gets both. To check instead, undo your changes and tap Retry.")
            }
            .confirmationDialog("Switch to plain text?", isPresented: $confirmPlainMode, titleVisibility: .visible) {
                Button("Use plain text", role: .destructive) {
                    withAnimation(.snappy) { apply(composerBody.toPlain()) }
                }
            } message: {
                Text(plainModeMessage)
            }
    }

    private var withDraftLoad: some View {
        withConfirmations
            .onAppear {
                store.bind(env.session.workspaceOwner)
                // Read again before every write, send and AI request, and after the awaits inside them.
                store.setWriteGate { [weak store = store, env = env] in
                    guard let store, let owner = store.owner, let user = env.session.user, user.id == owner.userID else { return false }
                    return !env.session.restricted && store.belongs(to: env.session.workspaceOwner) && env.session.canAct(.accessUnibox)
                }
                // A restored draft the server does not have yet is written now.
                if canWrite, store.hasUnsavedChanges(draftPayload) {
                    store.scheduleAutosave(env.api, payload: draftPayload)
                } else if partnerPaused, store.hasUnsavedChanges(draftPayload) {
                    store.suspendWrites()
                }
            }
            .task {
                // Pins the sign-in; edits an earlier window of this draft held under it are written now.
                guard await store.attach(env.api, owner: env.session.workspaceOwner),
                      canWrite, !sentOrDiscarded else { return }
                store.scheduleAutosave(env.api, payload: draftPayload)
            }
            .task(id: env.session.shellIdentity) { await booking.load(env.api, session: env.session) }
            .task(id: "\(primaryRecipient)|\(inOwnWorkspace)") {
                guard canCompose, inOwnWorkspace else { return }
                // Debounced rescoring as the recipient settles.
                if store.candidatesLoaded {
                    try? await Task.sleep(for: .milliseconds(400))
                }
                guard !Task.isCancelled else { return }
                await store.loadCandidates(env.api, to: primaryRecipient)
            }
    }

    private var withDraftSync: some View {
        withDraftLoad
            .onChange(of: draftPayload) {
                guard !sentOrDiscarded, canWrite else { return }
                store.scheduleAutosave(env.api, payload: draftPayload)
            }
            .onChange(of: canWrite) {
                guard !sentOrDiscarded else { return }
                if canWrite {
                    // Back in its own workspace or resumed: save the draft again. A send never restarts on its own.
                    if store.hasUnsavedChanges(draftPayload) { store.scheduleAutosave(env.api, payload: draftPayload) }
                } else if partnerPaused {
                    // Paused while open: a queued draft save does not leave; the text stays here.
                    store.suspendWrites()
                    withAnimation(.snappy) { aiBarVisible = false }
                }
            }
            .onChange(of: store.partnerRefusal) {
                // The server said paused before the cached state did: read the workspace state again.
                guard let refusal = store.partnerRefusal else { return }
                env.session.notePartnerRefusal(refusal.code, in: store.owner?.orgID)
            }
            .onDisappear {
                draftTask?.cancel()
                guard !sentOrDiscarded, canCompose else { return }
                // Close keeps the draft; what cannot be saved now is held for its own workspace.
                store.flushOnClose(env.api, payload: draftPayload, signedIn: ownerSignedIn)
            }
    }

    /// Close: waits for the save so a failure is said, not swallowed.
    private func close() {
        guard canCompose, !sentOrDiscarded, store.hasUnsavedChanges(draftPayload) else {
            dismiss()
            return
        }
        // Another workspace open, or this one paused: the edits are held on this device instead.
        guard canWrite else {
            confirmUnsavedClose = true
            return
        }
        isClosing = true
        Task {
            let saved = await store.flush(env.api, payload: draftPayload)
            isClosing = false
            if saved { dismiss() } else { confirmUnsavedClose = true }
        }
    }

    private func discardDraft() {
        guard canWrite else {
            store.setError(partnerPaused ? ComposePause.composerNotice(env.session) : "Switch back to this draft's workspace to discard it.")
            return
        }
        draftTask?.cancel()
        isClosing = true
        Task {
            let gone = await store.discard(env.api)
            isClosing = false
            if gone {
                sentOrDiscarded = true
                dismiss()
            } else {
                store.reopen()
                store.setError("The saved copy couldn't be deleted. Check your connection and try again.")
            }
        }
    }

    private var workspaceBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.2.swap")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WTheme.negative)
            Text("This email belongs to another workspace. Switch back to send or save it.")
                .font(.footnote)
                .foregroundStyle(WTheme.negative)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 40)
    }

    private var pauseBanner: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Tone.amber.color)
                .accessibilityHidden(true)
            Text(ComposePause.composerNotice(env.session))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 40)
        .accessibilityElement(children: .combine)
    }

    // MARK: History

    private func openHistory() {
        guard let address = historyAddress else { return }
        refocusBody = bodyFocused
        historyTarget = HistoryTarget(address: address)
    }

    /// The contact's name, only for a member who may read contacts and only for this exact address.
    private func historyDisplayName(_ address: String) -> String? {
        guard !env.session.restricted, env.session.can(.viewContacts),
              let contact = matchedContact, contact.email?.lowercased() == address else { return nil }
        let name = contact.displayName
        return name.lowercased() == address ? nil : name
    }

    /// The mailbox with the most past messages to this address, from the scoring of this same address.
    private func historyAffinity(_ address: String) -> String? {
        guard store.candidatesAddress.lowercased() == address else { return nil }
        let top = store.candidates.filter { ($0.historyMessages ?? 0) > 0 }
            .max { ($0.historyMessages ?? 0) < ($1.historyMessages ?? 0) }
        return top.map { "Usually from \($0.email)" }
    }

    // MARK: Template fields

    /// `{{...}}` tokens still in the subject or body; compose sends them as typed.
    private var unresolvedFields: [String] {
        let text = [subject, bodyHTML ?? messageBody].joined(separator: "\n")
        guard text.contains("{{") else { return [] }
        return TemplateVariables.tokens(in: text).map { "{{\($0)}}" }
    }

    /// The contact the server matched to the exact address typed, offered only on request.
    private var matchedContact: Contact? {
        guard let contact = store.contact, store.candidatesAddress == primaryRecipient,
              let email = contact.email, email.caseInsensitiveCompare(primaryRecipient) == .orderedSame else { return nil }
        return contact
    }

    private var fieldsBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "curlybraces")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Tone.amber.color)
            Text("Unfilled \(unresolvedFields.count == 1 ? "field" : "fields"): \(unresolvedFields.joined(separator: ", ")). They are sent as typed.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 40)
        .accessibilityElement(children: .combine)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            if isClosing {
                ProgressView()
            } else {
                Button {
                    close()
                } label: {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel("Close")
            }
        }
        ToolbarItem(placement: .principal) {
            VStack(spacing: 0) {
                Text("New email")
                    .font(.headline)
                switch store.saveState {
                case .idle:
                    EmptyView()
                case .saving, .saved:
                    Text(store.saveState == .saving ? "Saving…" : "Saved")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .contentTransition(.opacity)
                case let .failed(message):
                    Button {
                        guard canWrite else { return }
                        store.retrySave(env.api, payload: draftPayload)
                    } label: {
                        Text(canWrite ? "\(message) Retry" : message)
                            .font(.caption2)
                            .foregroundStyle(WTheme.negative)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canWrite)
                    .accessibilityHint(canWrite ? "Saves the draft again" : "")
                }
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if store.isSending {
                ProgressView()
            } else {
                Button {
                    requestSend()
                } label: {
                    Image(systemName: sendMode == .scheduled ? "clock.badge.checkmark" : "paperplane.fill")
                }
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel(sendMode == .instant ? "Send" : sendMode == .smart ? "Queue" : "Schedule")
            }
            Menu {
                Picker("When to send", selection: $sendMode) {
                    Label("Send now", systemImage: "paperplane").tag(UniboxSendMode.instant)
                    Label("Smart send", systemImage: "wand.and.stars").tag(UniboxSendMode.smart)
                    if sendMode == .scheduled {
                        Label("Scheduled", systemImage: "clock").tag(UniboxSendMode.scheduled)
                    }
                }
                Button {
                    showSchedulePicker = true
                } label: {
                    Label(
                        sendMode == .scheduled ? "Change send time" : "Schedule send",
                        systemImage: "clock"
                    )
                }
                if canAI {
                    Button {
                        withAnimation(.snappy) { aiBarVisible = true }
                    } label: {
                        Label("Write with AI", systemImage: "sparkles")
                    }
                }
                Button {
                    toggleFormatting()
                } label: {
                    Label(bodyHTML == nil ? "Use formatting" : "Use plain text",
                          systemImage: bodyHTML == nil ? "textformat" : "text.alignleft")
                }
                if canTemplates {
                    Button {
                        showTemplates = true
                    } label: {
                        Label("Templates", systemImage: "doc.on.doc")
                    }
                }
                if bookingURL != nil {
                    Button {
                        insertBookingLink()
                    } label: {
                        Label("Insert booking link", systemImage: "calendar.badge.plus")
                    }
                }
                if canSeeds {
                    Button {
                        showSeedPicker = true
                    } label: {
                        Label("Add seed inboxes", systemImage: "tray.2")
                    }
                }
                if historyAddress != nil {
                    Button {
                        openHistory()
                    } label: {
                        Label("History with recipient", systemImage: "clock.arrow.circlepath")
                    }
                }
                Button(role: .destructive) {
                    confirmDiscard = true
                } label: {
                    Label("Discard draft", systemImage: "trash")
                }
                .disabled(!canWrite)
            } label: {
                Image(systemName: "ellipsis")
            }
            .sensoryFeedback(.selection, trigger: sendMode)
        }
    }

    // MARK: Rows

    private var hairline: some View { Divider() }

    /// From row: the chosen sender, or the Auto pick with the live
    /// recommendation as it scores against the typed recipient.
    private var fromRow: some View {
        Button {
            showFromPicker = true
        } label: {
            HStack(spacing: 12) {
                Text("From")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
                if fromAccountID.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WTheme.accent)
                        Text(autoLabel)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                } else {
                    Text(selectedCandidate?.email ?? "Mailbox")
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Choose sending mailbox")
    }

    private var selectedCandidate: ComposeCandidate? {
        store.candidates.first { $0.id == fromAccountID }
    }

    private var autoLabel: String {
        if let autoTagID,
           let tag = env.session.user?.tags?.first(where: { $0.id == autoTagID }) {
            let name = tag.name ?? "tag"
            if let best = store.bestCandidate(inTag: autoTagID) {
                return "Auto in \(name) · \(best.email)"
            }
            return "Auto in \(name)"
        }
        if let recommended = store.recommendedCandidate {
            return "Auto · \(recommended.email)"
        }
        return "Auto · best mailbox"
    }

    private func suppressionBanner(_ suppression: ComposeSuppression) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WTheme.negative)
            Text("\(primaryRecipient) is suppressed\(suppression.reason.map { " (\($0))" } ?? "") — sending will be rejected")
                .font(.footnote)
                .foregroundStyle(WTheme.negative)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 40)
    }

    private var scheduleBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: sendMode == .scheduled ? "clock" : "wand.and.stars")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WTheme.accent)
            Text(
                sendMode == .scheduled
                    ? "Scheduled for \(scheduledAt.formatted(date: .abbreviated, time: .shortened))"
                    : "Smart send: goes out at the next safe slot for the mailbox"
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            Spacer(minLength: 8)
            Button {
                withAnimation(.snappy) { sendMode = .instant }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.tertiary)
            }
            .accessibilityLabel("Send now instead")
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 40)
        .contentShape(Rectangle())
        .onTapGesture {
            if sendMode == .scheduled { showSchedulePicker = true }
        }
    }

    // MARK: Editor

    @ViewBuilder
    private var editor: some View {
        if bodyHTML != nil {
            ScrollView {
                NativeEmailEditor(
                    plain: $messageBody,
                    html: htmlBinding,
                    title: "Message",
                    style: .inline,
                    showLibrary: canUseImageLibrary,
                    htmlLimit: ComposerBody.partByteLimit,
                    plainLimit: ComposerBody.partByteLimit,
                    placeholder: "Compose email",
                    toPlain: { EmailPlainText.outreach(html: $0) },
                    onInterrupted: { plain, html in
                        // Built from the arguments: during a teardown this view's state may no longer update.
                        var payload = draftPayload
                        payload.body = plain
                        payload.bodyHTML = html
                        messageBody = plain
                        bodyHTML = html
                        guard canCompose, !sentOrDiscarded else { return }
                        store.keepInterrupted(env.api, payload: payload, signedIn: ownerSignedIn)
                    }
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            .scrollDismissesKeyboard(.interactively)
        } else {
            plainEditor
        }
    }

    private var plainEditor: some View {
        TextEditor(text: $messageBody, selection: $selection)
            .focused($bodyFocused)
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 11)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay(alignment: .topLeading) {
                if messageBody.isEmpty {
                    Text("Compose email")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 14)
                        .padding(.leading, 16)
                        .allowsHitTesting(false)
                }
            }
    }

    // MARK: Body helpers

    /// Says what plain text keeps, and when the result needs shortening before it can be sent.
    private var plainModeMessage: String {
        let next = composerBody.toPlain()
        guard next.overPlainLimit else { return "Formatting, links and images are removed. All the text is kept." }
        return "Formatting, links and images are removed. All the text is kept, but at \(next.plainLength.formatted()) characters "
            + "it's over the \(ComposerBody.plainLimit.formatted()) plain-text limit, so it needs shortening before it can be sent."
    }

    /// Formatting on keeps the typed text; formatting off asks first when it would drop markup.
    private func toggleFormatting() {
        if bodyHTML == nil {
            selection = nil
            aiUndo = nil
            withAnimation(.snappy) { apply(composerBody.toHTML()) }
        } else if composerBody.hasContent {
            confirmPlainMode = true
        } else {
            withAnimation(.snappy) { apply(composerBody.toPlain()) }
        }
    }

    /// Appends the workspace's scheduling link, prefilled with the first recipient, like the web.
    private func insertBookingLink() {
        guard inOwnWorkspace,
              let link = booking.link(for: primaryRecipient.isEmpty ? nil : primaryRecipient, session: env.session) else { return }
        aiUndo = nil
        withAnimation(.snappy) { apply(composerBody.appending(link)) }
        draftDonePulse += 1
    }

    /// Adds confirmed seeds to To after rechecking member, workspace, server and access, refusing duplicates and overflow past the cap.
    private func addSeeds(_ emails: [String], scope: ComposeSeedScope) -> String? {
        guard canSeeds,
              env.session.workspaceOwner == WorkspaceOwner(userID: scope.userID, orgID: scope.orgID),
              APIClient.originKey() == scope.origin else {
            return "Your access or workspace changed, so nothing was added."
        }
        var taken = Set((allTo + allCc + allBcc).map { UniboxAddress.bare($0).lowercased() })
        if !fromAccountID.isEmpty, let sender = selectedCandidate?.email { taken.insert(sender.lowercased()) }
        var fresh: [String] = []
        for email in emails where ComposeEmailAddress.isValid(email) && taken.insert(email.lowercased()).inserted {
            fresh.append(email)
        }
        guard fresh.count == emails.count else {
            return "Some of these are already on this email or are the sender now. Review the pick and add again."
        }
        guard allTo.count + fresh.count <= ComposeSeedPickerSheet.fieldLimit else {
            return "To holds at most \(ComposeSeedPickerSheet.fieldLimit) addresses and has \(allTo.count). Deselect \(allTo.count + fresh.count - ComposeSeedPickerSheet.fieldLimit) to add the rest."
        }
        // Typed-but-uncommitted text stays in the field untouched; the seeds join the committed chips.
        withAnimation(.snappy) { to.append(contentsOf: fresh) }
        seedUndo = fresh
        return nil
    }

    /// Removes exactly the addresses the last seed add put in To, leaving everything else as it is now.
    private func undoSeeds() {
        let added = Set(seedUndoLive.map { $0.lowercased() })
        seedUndo = nil
        withAnimation(.snappy) { to.removeAll { added.contains($0.lowercased()) } }
    }

    /// A template with `{{.Field}}` tokens opens the fill-in sheet first, since compose sends don't render them.
    private func applyTemplate(_ template: EmailTemplate) {
        if draftPhase != .idle {
            store.setError("Keep or discard the AI draft before adding a template.")
            return
        }
        guard canTemplates else { return }
        if template.mergeFields.isEmpty {
            insertTemplate(subject: template.subject, html: template.bodyHTML, plain: template.bodyPlain, name: template.name)
        } else {
            fillTemplate = template
        }
    }

    /// Empty body: the template replaces it; otherwise it goes below. Its subject only fills an empty subject.
    private func insertTemplate(subject templateSubject: String?, html: String?, plain: String?, name: String) {
        guard inOwnWorkspace else { return }
        let next = composerBody.applying(templateHTML: html, templatePlain: plain)
        if next.tooLong {
            store.setError("\"\(name)\" is too long to add to this email.")
            return
        }
        aiUndo = nil
        selection = nil
        withAnimation(.snappy) { apply(next) }
        if let templateSubject, !templateSubject.isEmpty,
           subject.trimmingCharacters(in: .whitespaces).isEmpty {
            subject = templateSubject
        }
    }

    private func restorePreDraft() {
        if let preDraftBody {
            messageBody = preDraftBody
            bodyHTML = preDraftHTML
        }
    }

    // MARK: Helper bar

    @ViewBuilder
    private var helperBar: some View {
        VStack(spacing: 0) {
            Divider()
            switch draftPhase {
            case .generating:
                draftStatusRow
            case .question:
                questionBar
            case .review:
                draftReviewBar
            case .idle:
                if aiBarVisible {
                    aiPromptBar
                } else {
                    helperRow
                }
            }
        }
        .background(.bar)
    }

    private var helperRow: some View {
        HStack(spacing: 18) {
            if canAI { aiMenu }
            if aiUndo != nil {
                Button {
                    withAnimation(.snappy) {
                        messageBody = aiUndo ?? messageBody
                        aiUndo = nil
                    }
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(TapScaleStyle())
                .transition(.opacity)
            }
            Button {
                toggleFormatting()
            } label: {
                Image(systemName: bodyHTML == nil ? "textformat" : "text.alignleft")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(bodyHTML == nil ? Color.secondary : WTheme.accent)
                    .frame(minWidth: 32, minHeight: 32)
            }
            .buttonStyle(TapScaleStyle())
            .accessibilityLabel(bodyHTML == nil ? "Use formatting" : "Use plain text")
            if bookingURL != nil {
                Button {
                    insertBookingLink()
                } label: {
                    Image(systemName: "calendar.badge.plus")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 32, minHeight: 32)
                }
                .buttonStyle(TapScaleStyle())
                .accessibilityLabel("Insert booking link")
            }
            if historyAddress != nil {
                Button {
                    openHistory()
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 32, minHeight: 32)
                }
                .buttonStyle(TapScaleStyle())
                .accessibilityLabel("History with recipient")
                .accessibilityHint("Shows past conversations with the first recipient. Your draft stays open.")
            }
            Spacer(minLength: 0)
            if isRewriting {
                ProgressView().controlSize(.small)
            } else {
                Text(composerBody.sizeLabel)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(composerBody.blocksSend ? WTheme.negative : Color.secondary)
                    .accessibilityLabel(composerBody.sizeAccessibilityLabel)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// Text the user has highlighted in the editor, if any — AI actions then
    /// target just that range instead of the whole draft.
    private var selectedTextRange: Range<String.Index>? {
        guard let selection, !selection.isInsertion,
              case let .selection(range) = selection.indices,
              !range.isEmpty else { return nil }
        return range
    }

    /// AI dropdown: grounded draft, selection rewrites when text is
    /// highlighted, and quick rewrites of the whole body otherwise.
    private var aiMenu: some View {
        Menu {
            Section(WorkspaceAICost.menuHeader(env.session.aiMetered, rewritesNeedText: bodyHTML != nil)) {
                Button {
                    startAIDraft(instruction: nil)
                } label: {
                    Label("Write this email for me", systemImage: "sparkles")
                }
                Button {
                    withAnimation(.snappy) { aiBarVisible = true }
                } label: {
                    Label("Write from instructions", systemImage: "square.and.pencil")
                }
            }
            // Capture the range at menu build: opening the menu can drop the
            // editor's focus and clear the live selection state.
            if canRewrite, let range = selectedTextRange {
                Section("Selected text") {
                    ForEach(AISelectionAction.allCases) { action in
                        Button(action.label) {
                            Task { await rewriteSelection(action.instruction, range) }
                        }
                    }
                    Button("Custom…") {
                        editingSelection = EditingSelection(range: range, body: messageBody)
                        withAnimation(.snappy) { aiBarVisible = true }
                    }
                }
            } else if canRewrite, !messageBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section("Rewrite draft") {
                    Button("Improve writing") {
                        Task { await rewriteDraft("Improve the writing of this email; keep the meaning and roughly the same length") }
                    }
                    Button("Shorten") {
                        Task { await rewriteDraft("Make this email shorter and tighter without losing the point") }
                    }
                    Button("More formal") {
                        Task { await rewriteDraft("Rewrite this email in a more formal, professional tone") }
                    }
                    Button("Fix spelling & grammar") {
                        Task { await rewriteDraft("Fix the spelling and grammar of this email; change nothing else") }
                    }
                }
            }
        } label: {
            Label("AI", systemImage: "sparkles")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Tone.indigo.color)
        }
        .disabled(isRewriting || draftPhase != .idle)
    }

    /// Instruction bar: what the email should accomplish (feeds the grounded
    /// draft endpoint), or the edit to make when a selection is captured.
    private var aiPromptBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Tone.indigo.color)
            if editingSelection != nil {
                Text("Editing selection")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Tone.indigo.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Tone.indigo.background, in: Capsule())
                    .fixedSize()
            }
            TextField(
                editingSelection == nil ? "What should this email do?" : "Describe the edit",
                text: $aiPrompt,
                axis: .vertical
            )
            .font(.subheadline)
            .lineLimit(1 ... 3)
            .focused($aiFocused)
            .onSubmit { submitPrompt() }
            Button {
                submitPrompt()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(
                        aiPrompt.trimmingCharacters(in: .whitespaces).isEmpty
                            ? Color(.systemGray3) : Tone.indigo.color
                    )
            }
            .disabled(aiPrompt.trimmingCharacters(in: .whitespaces).isEmpty)
            .accessibilityLabel(editingSelection == nil ? "Draft email" : "Rewrite selection")
            Button {
                editingSelection = nil
                withAnimation(.snappy) { aiBarVisible = false }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.tertiary)
            }
            .accessibilityLabel("Close AI")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .task { aiFocused = true }
    }

    private static let draftStages = ["Reading contact history…", "Writing your email…", "Polishing…"]

    private var draftStatusRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Tone.indigo.color)
                .symbolEffect(.pulse, isActive: !reduceMotion)
            Group {
                if reduceMotion {
                    Text(Self.draftStages[draftStage])
                } else {
                    Text(Self.draftStages[draftStage])
                        .skeletonShimmer()
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .id(draftStage)
            .transition(.opacity)
            Spacer(minLength: 8)
            Button {
                cancelAIDraft()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.tertiary)
            }
            .accessibilityLabel("Cancel draft")
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
    }

    /// The model asked instead of inventing a pitch: show the question with
    /// an inline answer field; answering re-runs the draft with the context.
    private var questionBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "questionmark.bubble")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Tone.indigo.color)
                Text(pendingQuestion ?? "")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Button {
                    dismissQuestion()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.tertiary)
                }
                .accessibilityLabel("Dismiss question")
            }
            HStack(spacing: 8) {
                TextField("Answer to continue…", text: $questionAnswer, axis: .vertical)
                    .font(.subheadline)
                    .lineLimit(1 ... 3)
                    .focused($answerFocused)
                    .onSubmit { submitAnswer() }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                Button {
                    submitAnswer()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(
                            questionAnswer.trimmingCharacters(in: .whitespaces).isEmpty
                                ? Color(.systemGray3) : Tone.indigo.color
                        )
                }
                .disabled(questionAnswer.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Answer and draft")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .task { answerFocused = true }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var draftReviewBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Tone.indigo.color)
                Text(draftUsage.map { "Draft ready · \($0)" } ?? "Draft ready")
                    .font(.footnote.weight(.semibold))
                Spacer(minLength: 0)
            }
            if let draftGrounding {
                Text(draftGrounding)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if adjustOpen {
                HStack(spacing: 8) {
                    TextField("shorter, mention pricing…", text: $adjustText)
                        .font(.subheadline)
                        .focused($adjustFocused)
                        .onSubmit { submitAdjust() }
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(
                            Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                    Button {
                        submitAdjust()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(
                                adjustText.trimmingCharacters(in: .whitespaces).isEmpty
                                    ? Color(.systemGray3) : Tone.indigo.color
                            )
                    }
                    .disabled(adjustText.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Regenerate with adjustment")
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(spacing: 8) {
                reviewButton("Keep", prominent: true) { keepAIDraft() }
                reviewButton("Adjust") {
                    withAnimation(.snappy) { adjustOpen.toggle() }
                    adjustFocused = true
                }
                reviewButton("Retry") { retryAIDraft() }
                reviewButton("Discard") { discardAIDraft() }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func reviewButton(_ title: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(prominent ? Color.white : Tone.indigo.color)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    prominent ? AnyShapeStyle(Tone.indigo.color) : AnyShapeStyle(Tone.indigo.background),
                    in: Capsule()
                )
        }
        .buttonStyle(TapScaleStyle())
    }

    // MARK: AI flow

    /// Routes the prompt bar's go action: a custom selection edit when a
    /// range is captured, the grounded draft otherwise.
    private func submitPrompt() {
        let instruction = aiPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else { return }
        if let editing = editingSelection {
            guard messageBody == editing.body else {
                store.setError("The selection changed. Highlight the text again.")
                editingSelection = nil
                return
            }
            Task {
                if await rewriteSelection(instruction, editing.range) {
                    editingSelection = nil
                    withAnimation(.snappy) {
                        aiBarVisible = false
                        aiPrompt = ""
                    }
                }
            }
            return
        }
        withAnimation(.snappy) {
            aiBarVisible = false
            aiPrompt = ""
        }
        startAIDraft(instruction: instruction)
    }

    /// Rewrites just the highlighted range through /generation/edit; the full
    /// draft rides along as fenced context. Bails out if the body changed
    /// while the request was in flight (the range would slice wrong).
    @discardableResult
    private func rewriteSelection(_ instruction: String, _ range: Range<String.Index>) async -> Bool {
        let original = messageBody
        let fragment = String(original[range])
        isRewriting = true
        defer { isRewriting = false }
        let subjectLine = subject.trimmingCharacters(in: .whitespaces)
        let contextBlock = subjectLine.isEmpty ? original : "Subject: \(subjectLine)\n\n\(original)"
        do {
            let request = AIEditRequest(text: fragment, instruction: instruction, context: contextBlock, tone: nil)
            let response: AIWriteResponse = try await store.run { try await env.api.post("generation/edit", body: request, idempotent: true) }
            guard messageBody == original else {
                store.setError("The draft changed while AI was working. Try again.")
                return false
            }
            withAnimation(.snappy) {
                aiUndo = original
                messageBody.replaceSubrange(range, with: response.text)
                selection = nil
            }
            return true
        } catch {
            handleAIError(error)
            return false
        }
    }

    /// Kicks off the grounded compose draft. A `question` result pauses into
    /// the answer phase; a `text` result types in and springs the review bar.
    private func startAIDraft(instruction: String?) {
        guard draftPhase == .idle || draftPhase == .question else { return }
        if draftPhase == .idle { baseInstruction = instruction }
        selection = nil
        if preDraftBody == nil {
            preDraftBody = messageBody
            preDraftHTML = bodyHTML
        }
        withAnimation(.snappy) {
            aiBarVisible = false
            adjustOpen = false
            pendingQuestion = nil
            draftPhase = .generating
            draftStage = 0
        }
        let effectiveInstruction = instruction
        draftTask?.cancel()
        draftTask = Task {
            let cycler = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return }
                    withAnimation(.snappy) {
                        draftStage = (draftStage + 1) % Self.draftStages.count
                    }
                }
            }
            defer { cycler.cancel() }
            do {
                let response = try await store.aiDraft(
                    env.api,
                    to: primaryRecipient.isEmpty ? nil : primaryRecipient,
                    subject: subject.trimmingCharacters(in: .whitespaces).isEmpty ? nil : subject,
                    instruction: effectiveInstruction
                )
                guard !Task.isCancelled else { return }
                cycler.cancel()
                if let question = response.question, !question.isEmpty {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        pendingQuestion = question
                        questionAnswer = ""
                        draftPhase = .question
                    }
                    return
                }
                draftUsage = response.usage
                draftGrounding = response.groundingLine
                await revealDraft(response.text ?? "")
                guard !Task.isCancelled else { return }
                draftDonePulse += 1
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    draftPhase = .review
                }
            } catch is CancellationError {
                // Cancel already restored the body.
            } catch {
                guard !Task.isCancelled else { return }
                preDraftBody = nil
                withAnimation(.snappy) { draftPhase = .idle }
                handleAIError(error)
            }
        }
    }

    private func submitAnswer() {
        let answer = questionAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, let question = pendingQuestion else { return }
        var combined = "Question you asked: \(question)\nAnswer: \(answer)"
        if let base = baseInstruction, !base.isEmpty {
            combined = base + "\n" + combined
        }
        questionAnswer = ""
        startAIDraft(instruction: combined)
    }

    private func dismissQuestion() {
        pendingQuestion = nil
        preDraftBody = nil
        withAnimation(.snappy) { draftPhase = .idle }
    }

    /// Types the draft into the body: ~5ms/char in frame-sized chunks, capped
    /// at ~1.2s total; instant under reduce-motion.
    private func revealDraft(_ text: String) async {
        // A formatted body takes the draft as new paragraphs, in one step.
        if bodyHTML != nil {
            apply(composerBody.appending(text))
            return
        }
        let trimmed = messageBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = trimmed.isEmpty ? "" : messageBody + "\n\n"
        if reduceMotion {
            messageBody = prefix + text
            return
        }
        let chars = Array(text)
        let stepInterval = 0.03
        let total = min(Double(chars.count) * 0.005, 1.2)
        let steps = max(1, Int(total / stepInterval))
        let perStep = max(1, Int((Double(chars.count) / Double(steps)).rounded(.up)))
        var index = 0
        while index < chars.count {
            guard !Task.isCancelled else { return }
            index = min(index + perStep, chars.count)
            messageBody = prefix + String(chars[0 ..< index])
            if index < chars.count {
                try? await Task.sleep(for: .seconds(stepInterval))
            }
        }
    }

    private func cancelAIDraft() {
        draftTask?.cancel()
        draftTask = nil
        restorePreDraft()
        preDraftBody = nil
        draftUsage = nil
        draftGrounding = nil
        pendingQuestion = nil
        withAnimation(.snappy) {
            draftPhase = .idle
            adjustOpen = false
        }
    }

    private func keepAIDraft() {
        preDraftBody = nil
        withAnimation(.snappy) {
            draftPhase = .idle
            adjustOpen = false
        }
    }

    private func discardAIDraft() {
        restorePreDraft()
        preDraftBody = nil
        draftUsage = nil
        draftGrounding = nil
        withAnimation(.snappy) {
            draftPhase = .idle
            adjustOpen = false
        }
    }

    private func retryAIDraft() {
        restorePreDraft()
        withAnimation(.snappy) { draftPhase = .idle }
        startAIDraft(instruction: baseInstruction)
    }

    private func submitAdjust() {
        let instruction = adjustText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else { return }
        adjustText = ""
        restorePreDraft()
        withAnimation(.snappy) {
            draftPhase = .idle
            adjustOpen = false
        }
        var combined = instruction
        if let base = baseInstruction, !base.isEmpty {
            combined = base + "\nAdjustment: " + instruction
        }
        startAIDraft(instruction: combined)
    }

    /// Rewrites the whole body through /generation/edit (subject as context).
    private func rewriteDraft(_ instruction: String) async {
        let original = messageBody
        isRewriting = true
        defer { isRewriting = false }
        let subjectLine = subject.trimmingCharacters(in: .whitespaces)
        do {
            let request = AIEditRequest(text: original, instruction: instruction, context: subjectLine.isEmpty ? nil : "Subject: \(subjectLine)", tone: nil)
            let response: AIWriteResponse = try await store.run { try await env.api.post("generation/edit", body: request, idempotent: true) }
            guard messageBody == original else {
                store.setError("The draft changed while AI was working. Try again.")
                return
            }
            withAnimation(.snappy) {
                aiUndo = original
                messageBody = response.text
                selection = nil
            }
        } catch {
            handleAIError(error)
        }
    }

    private func handleAIError(_ error: Error) {
        if case ComposeError.paused = error {
            store.setError(partnerPaused ? ComposePause.composerNotice(env.session) : error.localizedDescription)
            return
        }
        if let apiError = error as? APIError {
            switch apiError {
            case let .server(status, _) where status == 402:
                store.setError("AI writing is paused: the workspace AI balance is used up.")
            case .rateLimited:
                store.setError("AI usage limit reached, try again later.")
            default:
                store.setError(apiError.localizedDescription)
            }
        } else {
            store.setError(error.localizedDescription)
        }
    }

    // MARK: Send

    /// Send button and Cmd-Return: one path, so a shortcut never skips a confirmation.
    private func requestSend() {
        guard canSend else { return }
        if unresolvedFields.isEmpty {
            Task { await send() }
        } else {
            confirmUnresolvedSend = true
        }
    }

    private func send() async {
        let parts = composerBody.outgoing
        let request = ComposeSendRequest(
            emailAccountID: fromAccountID,
            fromTagID: fromAccountID.isEmpty ? autoTagID : nil,
            to: allTo,
            cc: allCc.isEmpty ? nil : allCc,
            bcc: allBcc.isEmpty ? nil : allBcc,
            subject: subject.trimmingCharacters(in: .whitespaces),
            bodyHTML: parts.html,
            bodyPlain: parts.plain,
            sendMode: sendMode.rawValue,
            scheduledAt: sendMode == .scheduled ? scheduledAt : nil
        )
        guard canSend else { return }
        // A changed email after an attempt that may have gone out is a new email: the member chooses it.
        guard !store.needsConfirmation(request) else {
            confirmSendAgain = true
            return
        }
        draftTask?.cancel()
        do {
            let sentPayload = draftPayload
            let response = try await store.send(env.api, request: request)
            sentOrDiscarded = true
            // Undo and toasts belong to the workspace it went out in; a switch since then shows neither.
            if inOwnWorkspace { onSent(response, sentPayload) }
            dismiss()
        } catch ComposeError.alreadySending {
            return
        } catch ComposeError.paused {
            // Refused before anything left: the text stays, and nothing resends when the pause lifts.
            guard inOwnWorkspace else { return }
            store.setError(partnerPaused ? ComposePause.composerNotice(env.session) : ComposeError.paused.localizedDescription)
        } catch {
            // A switch or sign-out while it ran: this window shows nothing more for it.
            guard inOwnWorkspace else { return }
            store.setError(error.localizedDescription)
            // Edits made while it was sending are saved now that the draft is open again.
            if canWrite, store.hasUnsavedChanges(draftPayload) {
                store.scheduleAutosave(env.api, payload: draftPayload)
            }
        }
    }

    private func parse(_ raw: String) -> [String] {
        raw
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" })
            .map { UniboxAddress.bare(String($0).trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.isEmpty }
    }
}

// MARK: - From picker

/// Sender picker fed by `/unibox/compose/candidates`: the Auto row first,
/// then every active mailbox with auth state, today's budget, history with
/// the recipient, and the scorer's reasons. A compact tag menu (every tag
/// the user has) filters the list and scopes the Auto pick, web parity.
struct ComposeFromPicker: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let store: ComposeStore
    @Binding var selection: String
    /// Tag scope for Auto: set together with an empty selection when the
    /// user picks "Auto in <tag>"; cleared by plain Auto or an explicit pick.
    @Binding var autoTagID: String?

    @State private var query = ""
    @State private var activeTagID: String?

    init(store: ComposeStore, selection: Binding<String>, autoTagID: Binding<String?>) {
        self.store = store
        _selection = selection
        _autoTagID = autoTagID
        // Open on the scope that is already in effect so Auto shows checked.
        _activeTagID = State(initialValue: autoTagID.wrappedValue)
    }

    /// Every tag the user has, sorted by position; a tag created moments ago
    /// is immediately selectable even before any mailbox carries it.
    private var allTags: [UserGroup] {
        (env.session.user?.tags ?? []).sorted { ($0.position ?? 0) < ($1.position ?? 0) }
    }

    private var activeTag: UserGroup? {
        allTags.first { $0.id == activeTagID }
    }

    private var filtered: [ComposeCandidate] {
        var candidates = store.candidates
        if let activeTagID {
            candidates = candidates.filter { store.accountTags[$0.id]?.contains(activeTagID) == true }
        }
        let trimmed = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty else { return candidates }
        return candidates.filter {
            $0.email.lowercased().contains(trimmed)
                || ($0.name ?? "").lowercased().contains(trimmed)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Button {
                    selection = ""
                    autoTagID = activeTagID
                    dismiss()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(WTheme.accent)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(activeTag.map { "Auto in \($0.name ?? "tag")" } ?? "Auto")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(autoSubtitle)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 8)
                        if selection.isEmpty, autoTagID == activeTagID {
                            Image(systemName: "checkmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(WTheme.accent)
                        }
                    }
                    .padding(.vertical, 2)
                }

                ForEach(filtered) { candidate in
                    Button {
                        selection = candidate.id
                        autoTagID = nil
                        dismiss()
                    } label: {
                        candidateRow(candidate)
                    }
                }

                if store.candidatesLoaded, filtered.isEmpty, !query.isEmpty || activeTagID != nil {
                    Text(
                        query.isEmpty
                            ? "No mailbox carries this tag."
                            : "No mailbox matches \"\(query)\"."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Send from")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $query,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search mailboxes"
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if !allTags.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        tagFilterMenu
                    }
                }
            }
            .overlay {
                if !store.candidatesLoaded {
                    ProgressView()
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task {
            // Tag membership comes from the account directory; the picker
            // degrades to search-only when the member can't read it.
            await store.loadAccountTags(env.api, allowed: env.session.can(.viewCampaigns))
        }
    }

    /// Compact filter: "All tags" plus every tag with its color dot; the
    /// trigger names the active tag and takes its tint.
    private var tagFilterMenu: some View {
        Menu {
            Picker("Filter by tag", selection: $activeTagID.animation(.snappy)) {
                Text("All tags").tag(String?.none)
                ForEach(allTags) { tag in
                    Label {
                        Text(tag.name ?? "Tag")
                    } icon: {
                        Image.menuDot(Color(uniboxHex: tag.color) ?? WTheme.accent)
                    }
                    .tag(String?.some(tag.id))
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 12, weight: .semibold))
                Text(activeTag.map { $0.name ?? "Tag" } ?? "All tags")
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(
                activeTag.map { Color(uniboxHex: $0.color) ?? WTheme.accent } ?? Color.secondary
            )
        }
        .accessibilityLabel("Filter by tag")
    }

    private var autoSubtitle: String {
        if let activeTag {
            guard let best = store.bestCandidate(inTag: activeTag.id) else {
                return "No mailbox carries this tag"
            }
            return best.email
        }
        if let reason = store.recommendedReason, !reason.isEmpty,
           let recommended = store.recommendedCandidate {
            return "\(recommended.email) · \(reason)"
        }
        return "Pick the best mailbox for the recipient"
    }

    private func candidateRow(_ candidate: ComposeCandidate) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(authTone(candidate).color)
                .frame(width: 9, height: 9)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(candidate.email)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if candidate.recommended == true {
                        Text("Best")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Tone.emerald.color)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Tone.emerald.background, in: Capsule())
                    }
                }
                if let subtitle = subtitle(candidate) {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(candidate.sentToday ?? 0)/\(candidate.dailyLimit ?? 0)")
                    .font(.footnote.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(budgetTone(candidate).color)
                Text("today")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if selection == candidate.id {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WTheme.accent)
            }
        }
        .padding(.vertical, 2)
    }

    private func subtitle(_ candidate: ComposeCandidate) -> String? {
        var parts: [String] = []
        if let history = candidate.historyMessages, history > 0 {
            parts.append("\(history) past message\(history == 1 ? "" : "s")")
        }
        if let reasons = candidate.reasons, !reasons.isEmpty {
            parts.append(contentsOf: reasons.prefix(2))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func authTone(_ candidate: ComposeCandidate) -> Tone {
        switch candidate.authState {
        case "passing": return .emerald
        case "failing": return .rose
        default: return .slate
        }
    }

    private func budgetTone(_ candidate: ComposeCandidate) -> Tone {
        let remaining = candidate.remainingToday ?? 0
        if remaining <= 0 { return .rose }
        if remaining <= 5 { return .amber }
        return .slate
    }
}

extension Image {
    /// Colored dot for Menu rows: menus strip SwiftUI tints, so the color is
    /// baked into the UIImage with `.alwaysOriginal`.
    static func menuDot(_ tint: Color) -> Image {
        let config = UIImage.SymbolConfiguration(pointSize: 9, weight: .regular)
        guard let dot = UIImage(systemName: "circle.fill", withConfiguration: config)?
            .withTintColor(UIColor(tint), renderingMode: .alwaysOriginal)
        else { return Image(systemName: "circle.fill") }
        return Image(uiImage: dot)
    }
}

// MARK: - Limit banner

/// A size or delivery problem stated under the fields, with the one action that fixes it when there is one.
struct ComposeLimitBanner: View {
    let text: String
    let actionTitle: String?
    let action: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WTheme.negative)
                .accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .foregroundStyle(WTheme.negative)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .frame(minHeight: 40)
        .accessibilityElement(children: .contain)
    }
}

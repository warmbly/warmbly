import SwiftUI

/// Reply / compose sheet. Sends through `POST /v1/unibox/reply` (idempotent),
/// instant or scheduled per `UniboxSendMode`. Gate the caller with
/// `.accessUnibox`; this view assumes the permission was already checked.
struct UniboxComposer: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let context: UniboxComposeContext
    /// Opens the AI writer immediately (the thread's sparkle shortcut).
    var openAIOnAppear: Bool = false
    /// Starts a thread-grounded draft as soon as the sheet opens.
    var autoDraft: Bool = false
    /// Fields restored from an undone instant send; overrides the context's
    /// initial recipients/subject and pre-fills the body.
    var restore: UniboxReplySnapshot?
    /// The inbox agent's draft being edited; sending approves it when only the text changed.
    var agentDraft: AgentThreadDraft?
    /// Hands the edited text back when the sheet closes without sending.
    var onKeepDraft: ((String) -> Void)?
    /// The workspace mailboxes a non-agent reply or forward may leave from; nil keeps the context's sender.
    var senders: UniboxSenderDirectory?
    /// Called after a successful send with the snapshot of what went out, so
    /// the thread can refresh and offer undo-with-restore.
    var onSent: (UniboxSendResponse, UniboxReplySnapshot) -> Void

    @State private var store = UniboxComposerStore()
    /// The mailbox this reply leaves from: the context's default until the member picks another.
    @State private var senderID: String
    @State private var showSenderPicker = false
    /// A send is rechecking its mailbox; a second tap waits.
    @State private var checkingSender = false
    /// The address the member saw for the chosen mailbox when it was chosen; a send refuses a different one.
    @State private var chosenAddress: String?
    /// Why the last send stopped at its mailbox check; cleared when the member picks again.
    @State private var senderAlert: String?
    /// The address a restored draft showed for its mailbox, applied once the pick it restores lands.
    @State private var pendingSenderAddress: String?

    /// Where this reply's draft is kept on this device; nil for the agent's draft or a reply naming no message.
    @State private var savedDraftScope: EditorDraftScope?
    /// A draft found on this device as the sheet opened, waiting for the member to restore or set it aside.
    @State private var savedDraftOffer: SavedDraftOffer?
    /// The draft as last written to this device.
    @State private var lastSavedDraft: UniboxReplyDraft?
    @State private var draftSaveStatus: DraftSaveStatus = .idle
    @State private var autosaveTask: Task<Void, Never>?
    /// Sent or discarded: this sheet writes nothing more to this device.
    @State private var draftClosed = false
    @State private var draftScopeChecked = false
    /// What a send in flight carried, so a late success clears only that exact draft.
    @State private var sendingDraft: UniboxReplyDraft?
    @State private var confirmSetAsideSaved = false
    /// How far an earlier send of this text got, kept with the draft so it never reads as plainly unsent.
    @State private var sendMark: UniboxReplyDraft.SendMark?
    /// The member confirmed sending text that may already have gone out.
    @State private var duplicateConfirmed = false
    @State private var confirmPossibleDuplicate = false
    /// A file is saved for this reply but couldn't be read (device locked, damaged): nothing is written over it.
    @State private var savedDraftUnreadable = false
    /// The member signed out or another account signed in since the sheet opened: nothing more is written to this device.
    @State private var sessionLost = false

    /// The reply recipient's campaigns with a follow-up still queued, and the pause the member armed for them.
    @State private var followUps = UniboxFollowUpTargets()
    @State private var followUpChoice: UniboxFollowUpPauseChoice?
    @State private var followUpSelected: Set<String> = []
    @State private var showFollowUpSheet = false
    @State private var followUpNote: String?

    /// What this reply quotes of the message it answers and the ones before it.
    @State private var quote: UniboxReplyQuote
    @State private var confirmHistorySend = false

    private struct SavedDraftOffer: Equatable {
        var draft: UniboxReplyDraft
        var savedAt: Date
        /// The sheet opened on an undone send, and the saved draft differs from it.
        var conflict: Bool
    }

    private enum DraftSaveStatus: Equatable {
        case idle
        case saved(Date)
        /// What failed, and what Try again repeats.
        case failed(String, DraftRetry)
    }

    private enum DraftRetry: Equatable {
        case save, setAside, discard, recheck
    }
    @State private var to: [String]
    @State private var toText = ""
    @State private var cc: [String]
    @State private var ccText = ""
    @State private var bcc: [String] = []
    @State private var bccText = ""
    @State private var subject: String
    @State private var messageBody: String
    /// The HTML part; nil while the reply is plain text only (web parity: `ComposerBody.html`).
    @State private var bodyHTML: String?
    @State private var preDraftHTML: String?
    @State private var booking = ComposeBookingLink()
    @State private var confirmPlainMode = false
    @State private var showForwarded = false
    @State private var forwardedHeight: CGFloat = 80
    @State private var forwardedDetail: UniboxMessageDetail?
    @State private var showCcBcc: Bool
    @State private var sendMode: UniboxSendMode = .instant
    @State private var scheduledAt = Date().addingTimeInterval(3600)
    @State private var showSchedulePicker = false
    @State private var showTemplateBrowser = false
    @State private var didSend = false
    /// The member and workspace this sheet opened in; its sends and AI calls reach only that one.
    @State private var owner: WorkspaceOwner?
    /// The sign-in and server the sheet opened under; a later sign-in, even the same member's, sends nothing from it.
    @State private var identity: Int?
    @State private var origin = APIClient.originKey()
    @State private var fillTemplate: EmailTemplate?
    @State private var confirmUnresolvedSend = false
    @State private var confirmSendAgain = false
    @State private var confirmClose = false
    /// The agent's draft was claimed for a reply sent another way; a retry does not claim it again.
    @State private var agentClaimed = false
    /// The agent's draft was sent, dismissed or replaced elsewhere; nothing here approves or claims it.
    @State private var agentGone = false
    /// Asks before a reply sent another way dismisses the agent's pending draft.
    @State private var confirmDismissAgentDraft = false
    @State private var agentDismissConfirmed = false

    /// AI is inline, not a sheet: a prompt bar above the keyboard plus
    /// rewrite actions on the current draft or just the selected text,
    /// with one-tap undo.
    @State private var aiBarVisible: Bool
    @State private var aiPrompt = ""
    @State private var aiTone: AIWriteTone = .standard
    @State private var isGenerating = false
    @State private var aiUndo: String?
    @State private var selection: TextSelection?
    @FocusState private var aiFocused: Bool

    /// Thread-grounded draft flow: the request lifecycle, the body to restore
    /// on Discard/Retry, and the status/review UI above the keyboard.
    private enum AIDraftPhase { case idle, generating, review }
    @State private var draftPhase: AIDraftPhase = .idle
    @State private var draftStage = 0
    @State private var draftUsage: String?
    @State private var preDraftBody: String?
    @State private var draftTask: Task<Void, Never>?
    @State private var adjustOpen = false
    @State private var adjustText = ""
    @FocusState private var adjustFocused: Bool
    @State private var draftDonePulse = 0
    @State private var reviewActionPulse = 0

    /// Selection captured for a custom instruction ("Editing selection" mode);
    /// carries the body it was captured from so a stale range never slices.
    private struct EditingSelection {
        var range: Range<String.Index>
        var body: String
    }

    @State private var editingSelection: EditingSelection?

    /// Transient result chip floating over the helper bar.
    private struct AINotice: Equatable {
        var text: String
        var undo: Bool
    }

    @State private var notice: AINotice?
    @State private var noticeID = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Template names inline in the dropdown; the rest through the browser.
    @State private var templates = TemplatesStore()

    init(
        context: UniboxComposeContext,
        openAIOnAppear: Bool = false,
        autoDraft: Bool = false,
        restore: UniboxReplySnapshot? = nil,
        agentDraft: AgentThreadDraft? = nil,
        onKeepDraft: ((String) -> Void)? = nil,
        senders: UniboxSenderDirectory? = nil,
        onSent: @escaping (UniboxSendResponse, UniboxReplySnapshot) -> Void
    ) {
        self.context = context
        self.openAIOnAppear = openAIOnAppear
        self.autoDraft = autoDraft
        self.restore = restore
        self.agentDraft = agentDraft
        self.onKeepDraft = onKeepDraft
        self.senders = senders
        // The inbox agent's draft leaves from its reviewed mailbox; anything else keeps an earlier pick.
        _senderID = State(initialValue: agentDraft?.emailAccountID ?? restore?.senderMailboxID ?? context.chosenSenderID ?? context.defaultSenderID)
        _chosenAddress = State(initialValue: restore?.senderEmail)
        self.onSent = onSent
        _to = State(initialValue: restore?.to ?? context.to)
        _cc = State(initialValue: restore?.cc ?? context.cc)
        _bcc = State(initialValue: restore?.bcc ?? [])
        _subject = State(initialValue: restore?.subject ?? context.subject)
        _messageBody = State(initialValue: restore?.body ?? "")
        _bodyHTML = State(initialValue: restore?.html)
        _showCcBcc = State(initialValue: restore.map { !$0.cc.isEmpty || !$0.bcc.isEmpty } ?? !context.cc.isEmpty)
        _aiBarVisible = State(initialValue: openAIOnAppear)
        // The server quotes an approved agent draft by itself, and a forward carries its message whole.
        let quotes = agentDraft == nil && context.forward == nil
        _quote = State(initialValue: UniboxReplyQuote(messageID: quotes ? context.sourceMessageID : nil, original: context.answered,
                                                      choice: restore?.quote ?? UniboxQuoteChoice()))
    }

    /// Generation spends workspace credit, so it takes the action gate: off while a partner pauses the workspace.
    private var canAI: Bool { inOwnWorkspace && env.session.canAct(.useAI) }
    /// The workspace open now is the one this sheet was opened in.
    private var inOwnWorkspace: Bool { owner != nil && owner == env.session.workspaceOwner }
    /// The thread the AI drafts a reply from; a forward note is not a reply, so it has none.
    private var threadDraftID: String? { context.forward == nil ? context.threadID : nil }
    /// `/generation/edit` and `/generation/write` also require managing campaigns.
    private var canRewrite: Bool { canAI && !env.session.restricted && env.session.canAct(.manageCampaigns) && bodyHTML == nil }
    /// The prompt bar drafts through the thread when there is one, so it needs only AI.
    private var canPrompt: Bool { canAI && (threadDraftID != nil || canRewrite) }
    /// Templates are a workspace registry a restricted member does not reach.
    private var canTemplates: Bool { inOwnWorkspace && !env.session.restricted && env.session.can(.viewCampaigns) }

    /// A forward's note is optional: the forwarded message is the content.
    private var canSend: Bool {
        inOwnWorkspace
            // Rechecked at every send, so a role change or a partner pause while the sheet is open stops it here.
            && env.session.canAct(.accessUnibox)
            && !recipients.isEmpty
            && (context.forward != nil || !subject.trimmingCharacters(in: .whitespaces).isEmpty)
            && (composerBody.hasContent || context.forward != nil)
            // An approval sends the plain text through the agent's endpoint, whose cap is the draft's.
            && (sendsAsApproval ? AgentDraftApproval.problem(messageBody) == nil : !composerBody.blocksSend)
            && !store.isSending
            && !store.settled
            // The message answered must be fully known, and the sender settled and able to send.
            && context.problem == nil
            && (sendsAsApproval || senderProblem == nil)
            && !showSenderPicker
            && !showFollowUpSheet
            && !checkingSender
            && !scheduleBlocked
            // What gets quoted is settled and was seen before it can go out.
            && !quote.isWaiting
            && !quote.hasChanged
            // A draft still arriving, or a rewrite on its way, would send half a reply.
            && draftPhase != .generating
            && !isGenerating
    }

    // MARK: Sender

    /// A plain reply or forward picks its mailbox; the agent's draft stays on the one it was reviewed for.
    private var canPickSender: Bool {
        agentDraft == nil && !context.senderLocked && senders?.readable == true && inOwnWorkspace
            && !store.isSending && !store.settled
    }

    /// Why the chosen mailbox cannot send, from the directory read for this workspace.
    private var senderProblem: String? {
        guard let senders else { return nil }
        // Without the directory only the mailbox holding the conversation can be checked, so nothing else is sent from.
        if senders.holderOnly, agentDraft == nil, senderID != (context.holderMailboxID ?? context.defaultSenderID) {
            return "Your role doesn't list the workspace's mailboxes, so this can only go from the mailbox holding the conversation."
        }
        return senders.senderProblem(senderID)
    }

    /// Where a reply goes back to when the directory can't vouch for the pick: the holder when listing isn't permitted.
    private var fallbackSenderID: String {
        senders?.holderOnly == true ? (context.holderMailboxID ?? context.defaultSenderID) : context.defaultSenderID
    }

    /// Why nothing can be sent or generated from this sheet right now, though what is written stays.
    private var actionPause: String? {
        guard inOwnWorkspace, owner != nil else { return nil }
        if !env.session.workspaceWritable {
            return "This workspace is paused by its partner, so nothing can be sent and AI writing is off. What you wrote stays here and can be kept on this device."
        }
        if !env.session.canAct(.accessUnibox) {
            return "Your role can't send replies in this workspace any more. What you wrote stays here and can be kept on this device."
        }
        return nil
    }

    /// The address the reply leaves from, as shown before and after a pick.
    private var senderAddress: String {
        if let address = senders?.address(of: senderID) { return address }
        return senderID == context.defaultSenderID ? (context.accountEmail ?? "This mailbox") : "Another mailbox"
    }

    /// Says why the sender is the mailbox it is, or that a pick moved it off the default.
    private var senderNote: String? {
        let holder = context.holderMailboxID.flatMap { senders?.address(of: $0) }
        if senderID != context.defaultSenderID {
            let usual = senders?.address(of: context.defaultSenderID) ?? context.accountEmail
            return usual.map { "Sending from a different mailbox than usual (\($0)). The reply comes from \(senderAddress)." }
                ?? "Sending from a different mailbox than usual."
        }
        if context.senderReason == .answersFromSender, let holder {
            return "From the mailbox that emailed them. Their replies come to \(holder)."
        }
        return nil
    }

    private var signatureState: UniboxSignatureState {
        // The approve endpoint sends the reviewed draft through the agent's own path.
        guard !sendsAsApproval, let senders else { return .unknown }
        return senders.signature(of: senderID)
    }

    /// A scheduled send while the workspace's queue is full would be refused.
    private var scheduleBlocked: Bool { sendMode == .scheduled && senders?.atScheduleCap == true }

    /// Typed or changed text that closing would throw away. The agent's draft is handed back instead.
    private var hasMeaningfulEdits: Bool {
        guard !didSend, onKeepDraft == nil else { return false }
        // Already kept on this device exactly as shown: closing loses nothing.
        if savedDraftScope != nil, savedDraftOffer == nil, let lastSavedDraft, Self.sameContent(lastSavedDraft, currentReplyDraft) {
            return false
        }
        // Recipients, subject and From count as much as the body: closing must not drop them unasked.
        return !currentReplyDraft.sameContent(as: initialDraft)
    }

    /// The fields as the sheet opened.
    private var initialDraft: UniboxReplyDraft {
        UniboxReplyDraft(to: restore?.to ?? context.to, toText: "", cc: restore?.cc ?? context.cc, ccText: "",
                         bcc: restore?.bcc ?? [], bccText: "", showCcBcc: false,
                         subject: restore?.subject ?? context.subject, body: restore?.body ?? "", html: restore?.html,
                         senderMailboxID: agentDraft?.emailAccountID ?? restore?.senderMailboxID ?? context.chosenSenderID ?? context.defaultSenderID,
                         senderEmail: nil, quote: quote.choice)
    }

    /// The inbox agent's draft is approved as plain text, so it stays plain.
    private var canFormat: Bool { agentDraft == nil }
    /// The image library is a workspace registry; a restricted member does not reach it.
    private var canUseImageLibrary: Bool { inOwnWorkspace && !env.session.restricted && env.session.can(.viewCampaigns) }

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

    private var recipients: [String] {
        to + addresses(toText)
    }

    var body: some View {
        withSetUp
    }

    private var replyStack: some View {
        NavigationStack {
            VStack(spacing: 0) {
                fromRow
                hairline
                if let info = sourceSummary {
                    noteStrip(info)
                    hairline
                }
                if let offer = savedDraftOffer {
                    savedDraftBanner(offer)
                    hairline
                }
                RecipientField(label: "To", addresses: $to, text: $toText) {
                    if !showCcBcc {
                        Button {
                            withAnimation(.snappy) { showCcBcc = true }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(WTheme.inkSecondary)
                                .frame(width: 28, height: 28)
                                .background(WTheme.fill, in: Circle())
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
                TextField(text: $subject) {
                    Text("Subject").foregroundStyle(WTheme.inkTertiary)
                }
                .font(.system(size: 17, weight: .medium))
                .tracking(-0.2)
                .foregroundStyle(WTheme.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                hairline
                if let agentDraft {
                    agentBanner(agentDraft)
                    hairline
                }
                if let forward = context.forward {
                    forwardedBlock(forward)
                    hairline
                }
                if quote.isOffered {
                    quoteSection
                    hairline
                }
                if sendMode != .instant {
                    scheduleBanner
                    hairline
                }
                if followUpEligible, !followUps.campaigns.isEmpty || followUpChoice != nil || followUpNote != nil {
                    followUpRow
                    hairline
                }
                if let actionPause {
                    Text(actionPause)
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.negative)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    hairline
                }
                if owner != nil, !inOwnWorkspace {
                    Text("This reply belongs to another workspace. Switch back to send it.")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.negative)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    hairline
                }
                if !unresolvedFields.isEmpty, agentDraft == nil {
                    Text("Unfilled: \(unresolvedFields.joined(separator: ", ")). Replies send these as typed.")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    hairline
                }
                if let error = store.errorMessage {
                    Text(error)
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.negative)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    hairline
                }
                if let status = store.attempt.status, !store.settled {
                    // Unknown: only a new send is left, after confirming. Otherwise the unchanged retry asks for the first answer.
                    ComposeLimitBanner(text: status, actionTitle: store.attempt.outcomeUnknown ? "Send as new" : "Retry",
                                       action: { if store.attempt.outcomeUnknown { confirmSendAgain = true } else { requestSend() } })
                    hairline
                }
                if sendsAsApproval {
                    if AgentDraftApproval.length(messageBody) > AgentDraftApproval.bodyLimit, let problem = AgentDraftApproval.problem(messageBody) {
                        ComposeLimitBanner(text: problem, actionTitle: nil) {}
                        hairline
                    }
                } else if let problem = composerBody.limitProblem {
                    ComposeLimitBanner(text: agentDraft != nil && composerBody.overPlainLimit
                                           ? "Sent as a new reply, this is plain text up to \(ComposerBody.plainLimit.formatted()) characters. Shorten it by \((composerBody.plainLength - ComposerBody.plainLimit).formatted()) to send, or keep the drafted recipient and subject to send it through the inbox agent."
                                           : problem,
                                       actionTitle: canFormat && composerBody.overPlainLimit && !composerBody.tooLong ? "Use formatting" : nil) {
                        withAnimation(.snappy) { apply(composerBody.toHTML()) }
                    }
                    hairline
                }
                if savedDraftScope != nil, draftSaveStatus != .idle, savedDraftOffer == nil || draftFailed {
                    draftStatusLine
                    hairline
                }
                editor
            }
            .background(WTheme.canvas)
            .navigationTitle(context.forward != nil ? "Forward" : agentDraft == nil ? "Reply" : "Drafted reply")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(WTheme.canvas, for: .navigationBar)
            .toolbar { toolbarContent }
            .safeAreaInset(edge: .bottom) { helperBar }
        }
    }

    private var withPresentation: some View {
        replyStack
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .interactiveDismissDisabled(store.isSending || hasMeaningfulEdits)
            .sensoryFeedback(.impact(weight: .light), trigger: draftDonePulse)
            .sensoryFeedback(.selection, trigger: reviewActionPulse)
            .onDisappear {
                draftTask?.cancel()
                if !didSend { onKeepDraft?(messageBody) }
                // A sheet torn down without Send or Discard (an iPad resize, a swipe) keeps what was typed on this device.
                autosaveTask?.cancel()
                if !draftClosed, !didSend { _ = persistDraft() }
            }
    }

    private var withDraftTracking: some View {
        withPresentation
            .onChange(of: currentReplyDraft) { _, _ in scheduleAutosave() }
            .task(id: quoteLoadKey) { await quote.load(env.api, scope: pickerScope) }
            .task(id: followUpLoadKey) {
                // Typing settles before the recipient is looked up.
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                await followUps.load(env.api, scope: followUpEligible ? pickerScope : nil, recipient: followUpRecipient,
                                     threadID: answersOriginalSender ? context.threadID : nil,
                                     accountID: answersOriginalSender ? context.holderMailboxID : nil)
            }
            .onChange(of: followUpRecipient) { _, _ in
                // A pause is approved for one person; another recipient never inherits it.
                guard followUpChoice != nil else { return }
                followUpChoice = nil
                followUpSelected = []
                followUpNote = "The recipient changed, so the follow-up pause is off. Choose again if you want it."
            }
            .onChange(of: followUps.campaigns) { _, campaigns in
                // Refreshed campaigns never widen a pause: only the ones chosen and still listed stay chosen.
                followUpSelected.formIntersection(campaigns.map(\.id))
                if followUpChoice != nil, followUpSelected.isEmpty {
                    followUpChoice = nil
                    followUpNote = "None of the campaigns you chose has a follow-up queued any more, so the pause is off."
                }
            }
            .onChange(of: followUpChoice) { _, choice in
                if choice == nil { followUpSelected = [] } else { followUpNote = nil }
            }
            .onChange(of: draftPhase) { _, _ in scheduleAutosave() }
            .onChange(of: isGenerating) { _, _ in scheduleAutosave() }
            .onChange(of: env.session.workspaceOwner) { _, current in
                // Another member or workspace: nothing pending is written for this one.
                if current != owner { autosaveTask?.cancel() }
                // Signed out (even if the same member signs in again) or another account: this sheet never writes again.
                if current == nil || current?.userID != owner?.userID { sessionLost = true }
            }
            .task(id: senderID) {
                // A From outside the loaded pages (a restored draft, an earlier pick) is read exactly, so it shows as it is.
                guard let senders, pickerScope != nil, senders.account(senderID) == nil, !senders.holderOnly else { return }
                await senders.resolve(env.api, ids: [senderID])
            }
    }

    private var withSavedDraftPrompts: some View {
        withDraftTracking
            .confirmationDialog("This reply may already have been sent", isPresented: $confirmPossibleDuplicate, titleVisibility: .visible) {
                Button("Send it anyway") {
                    duplicateConfirmed = true
                    requestSend()
                }
                Button("Don't send", role: .cancel) {}
            } message: {
                Text(sendMarkWarning ?? "")
            }
            .confirmationDialog(savedDraftOffer?.conflict == true ? "Replace the saved version?" : "Discard the saved draft?",
                                isPresented: $confirmSetAsideSaved, titleVisibility: .visible) {
                Button(savedDraftOffer?.conflict == true ? "Replace saved version" : "Discard saved draft", role: .destructive) {
                    setAsideSavedDraft()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(savedDraftOffer?.conflict == true
                     ? "The version saved on this device is replaced by what's shown now. It can't be brought back."
                     : "The draft saved on this device is removed. It can't be brought back.")
            }
            .sheet(isPresented: $showSchedulePicker) {
                ComposeScheduleSheet(isPresented: $showSchedulePicker, scheduledAt: $scheduledAt) {
                    withAnimation(.snappy) { sendMode = .scheduled }
                }
            }
            .sheet(isPresented: $showTemplateBrowser) {
                UniboxTemplatePicker { template in insertTemplate(template) }
            }
    }

    private var withClosePrompts: some View {
        withSavedDraftPrompts
            .confirmationDialog("Switch to plain text?", isPresented: $confirmPlainMode, titleVisibility: .visible) {
                Button("Use plain text", role: .destructive) {
                    withAnimation(.snappy) { apply(composerBody.toPlain()) }
                }
            } message: {
                Text(plainModeMessage)
            }
            .confirmationDialog(canSaveOnClose ? "Keep this \(draftNoun)?" : "Discard this \(draftNoun)?", isPresented: $confirmClose, titleVisibility: .visible) {
                if canSaveOnClose {
                    Button("Save draft on this device") { saveDraftAndClose() }
                }
                Button("Discard \(draftNoun)", role: .destructive) { discardReplyAndClose() }
                Button("Keep editing", role: .cancel) {}
            } message: {
                Text(canSaveOnClose
                     ? "A saved draft stays on this device only, for this account and workspace, until you send or discard it. Nothing was sent."
                     : savedDraftOffer != nil
                     ? "What you wrote here isn't saved. The other draft saved on this device stays. Nothing was sent."
                     : "What you wrote isn't saved anywhere else. Nothing was sent.")
            }
            .confirmationDialog("Send this reply again?", isPresented: $confirmSendAgain, titleVisibility: .visible) {
                Button("Send as a new reply") {
                    store.sendAgainAnyway()
                    requestSend()
                }
                Button("Don't send", role: .cancel) {}
            } message: {
                Text(store.attempt.outcomeUnknown
                     ? "Warmbly couldn't confirm whether the last attempt went out. Check the thread first: if it did, the recipient gets this twice."
                     : "The last attempt may already have gone out, and this reply changed since. Sending it now is a new reply: if the first went out, the recipient gets both. To check instead, put it back as it was and tap Retry.")
            }
            .onAppear { if owner == nil { owner = env.session.workspaceOwner } }
            .task(id: env.session.shellIdentity) { await booking.load(env.api, session: env.session) }
    }

    private var withAgentPrompts: some View {
        withClosePrompts
            .sheet(item: $fillTemplate) { template in
                TemplateFieldsSheet(template: template, contact: nil, render: { values in
                    try await bound { try await env.api.post("templates/\(template.id)/render", body: TemplateRenderBody(variables: values)) }
                }, onInsert: { rendered in
                    applyTemplate(html: rendered.bodyHTML, plain: rendered.bodyPlain)
                }, onInsertUnfilled: {
                    applyTemplate(html: template.bodyHTML, plain: template.bodyPlain)
                })
            }
            .confirmationDialog("Dismiss the agent's draft and send this reply?", isPresented: $confirmDismissAgentDraft, titleVisibility: .visible) {
                Button("Dismiss draft and send") {
                    agentDismissConfirmed = true
                    requestSend()
                }
                if let agentDraft {
                    Button("Restore the drafted recipient and subject") {
                        withAnimation(.snappy) {
                            to = [agentDraft.toAddr]
                            toText = ""
                            cc = []
                            ccText = ""
                            bcc = []
                            bccText = ""
                            subject = agentDraft.subject
                            sendMode = .instant
                        }
                    }
                }
                Button("Keep editing", role: .cancel) {}
            } message: {
                Text("The recipient, copies, subject or timing differ from the inbox agent's draft, so this goes out as a new reply. The draft is dismissed first so it can't also be sent. If the reply then fails, the draft stays dismissed and your text stays here to send again.")
            }
            .confirmationDialog("\(sendLabel)?", isPresented: $confirmHistorySend, titleVisibility: .visible) {
                Button(sendLabel) { requestSend() }
                Button("Keep editing", role: .cancel) {}
            } message: {
                Text("All recipients will see \(quote.included.count + 1) quoted messages.")
            }
            .confirmationDialog("Send with unfilled fields?", isPresented: $confirmUnresolvedSend, titleVisibility: .visible) {
                Button("Send as written") { Task { await send() } }
                Button("Keep editing", role: .cancel) {}
            } message: {
                Text("\(unresolvedFields.joined(separator: ", ")) will reach the recipient exactly as typed. Replies don't fill template fields.")
            }
    }

    private var withSetUp: some View {
        withAgentPrompts
            .task {
                if owner == nil { owner = env.session.workspaceOwner }
                if chosenAddress == nil {
                    chosenAddress = senders?.address(of: senderID) ?? (senderID == context.defaultSenderID ? context.accountEmail : nil)
                }
                setUpSavedDraft()
                if identity == nil {
                    let pinned = await env.api.identity
                    if owner == env.session.workspaceOwner { identity = pinned }
                }
                if autoDraft, canAI, threadDraftID != nil, restore == nil {
                    startDraftReply(instruction: nil)
                }
                if canTemplates { await templates.load(env.api) }
            }
    }

    /// Inserts assistant/template text: replaces an empty draft, appends after
    /// a blank line otherwise.
    private func insert(_ text: String) {
        aiUndo = nil
        withAnimation(.snappy) { apply(composerBody.appending(text)) }
    }

    /// A template with `{{.Field}}` tokens opens the fill-in sheet first, since replies send them as typed.
    private func insertTemplate(_ template: EmailTemplate) {
        guard canTemplates else { return }
        if template.mergeFields.isEmpty {
            applyTemplate(html: template.bodyHTML, plain: template.bodyPlain)
        } else {
            fillTemplate = template
        }
    }

    /// A template carries its HTML verbatim, like the web; the agent's plain draft takes its text.
    private func applyTemplate(html: String?, plain: String?) {
        guard inOwnWorkspace else { return }
        let next = composerBody.applying(templateHTML: html, templatePlain: plain)
        if canFormat, next.tooLong {
            store.setError("This template is too long to add to this email.")
            return
        }
        aiUndo = nil
        selection = nil
        if canFormat {
            withAnimation(.snappy) { apply(next) }
        } else {
            insert(plain.flatMap { $0.isEmpty ? nil : $0 } ?? EmailPlainText.outreach(html: html ?? ""))
        }
    }

    /// `{{...}}` tokens still in the subject or body; the reply sends them as typed.
    private var unresolvedFields: [String] {
        let text = [subject, bodyHTML ?? messageBody].joined(separator: "\n")
        guard text.contains("{{") else { return [] }
        return TemplateVariables.tokens(in: text).map { "{{\($0)}}" }
    }

    /// Runs a request in the workspace this sheet opened in.
    private func bound<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        guard let owner, owner == env.session.workspaceOwner else { throw RequestScopeError.workspaceChanged }
        guard origin == APIClient.originKey() else { throw RequestScopeError.serverChanged }
        return try await WorkspaceContext.$identity.withValue(identity) {
            try await WorkspaceContext.$owner.withValue(owner) { try await operation() }
        }
    }

    /// Says what plain text keeps, and when the result needs shortening before it can be sent.
    private var plainModeMessage: String {
        let next = composerBody.toPlain()
        guard next.overPlainLimit else { return "Formatting, links and images are removed. All the text is kept." }
        return "Formatting, links and images are removed. All the text is kept, but at \(next.plainLength.formatted()) characters "
            + "it's over the \(ComposerBody.plainLimit.formatted()) plain-text limit, so it needs shortening before it can be sent."
    }

    /// Formatting on keeps the typed text; formatting off asks first when it would drop markup.
    private func toggleFormatting() {
        guard canFormat else { return }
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
        guard inOwnWorkspace, let link = booking.link(for: recipients.first, session: env.session) else { return }
        insert(link)
        reviewActionPulse += 1
    }

    private func restorePreDraft() {
        if let preDraftBody {
            messageBody = preDraftBody
            bodyHTML = preDraftHTML
        }
    }

    // MARK: Toolbar

    /// X to close, an ink send circle, and a menu holding the when-to-send
    /// choice plus the helpers.
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button {
                if hasMeaningfulEdits { confirmClose = true } else { closeKeepingDraft() }
            } label: {
                Image(systemName: "xmark")
            }
            .disabled(store.isSending)
            .accessibilityLabel("Close")
        }
        ToolbarItem(placement: .topBarTrailing) {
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
                if canTemplates {
                    Button {
                        showTemplateBrowser = true
                    } label: {
                        Label("Templates", systemImage: "doc.on.doc")
                    }
                }
                if canPrompt {
                    Button {
                        withAnimation(.snappy) { aiBarVisible = true }
                    } label: {
                        Label("Write with AI", systemImage: "sparkles")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .sensoryFeedback(.selection, trigger: sendMode)
        }
        ToolbarItem(placement: .topBarTrailing) {
            ReplySendCircle(
                symbol: sendMode == .scheduled ? "clock" : "arrow.up",
                title: sendsHistory ? sendLabel : nil,
                enabled: canSend,
                busy: store.isSending || quote.isWaiting
            ) {
                requestSend()
            }
            .accessibilityLabel(quote.isWaiting ? "Loading the quoted history" : sendLabel)
            .background { sendShortcut }
        }
        .sharedBackgroundVisibility(.hidden)
    }

    /// Cmd-Return sends at once, except with earlier messages quoted: then it asks.
    private var sendShortcut: some View {
        Button("") {
            if sendsHistory, canSend { confirmHistorySend = true } else { requestSend() }
        }
        .keyboardShortcut(.return, modifiers: .command)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Quote

    private var sendsHistory: Bool { !quote.included.isEmpty }

    private struct QuoteLoadKey: Hashable {
        let ready: Bool
        let off: Bool
    }

    private var quoteLoadKey: QuoteLoadKey { QuoteLoadKey(ready: pickerScope != nil, off: quote.choice.off) }

    private var quoteSection: some View {
        UniboxQuoteSection(
            quote: quote,
            source: context.source,
            timeZone: senders?.account(senderID)?.timezone.flatMap(TimeZone.init(identifier:)) ?? .gmt,
            onRetry: { Task { await quote.load(env.api, scope: pickerScope, force: true) } }
        )
        .disabled(store.isSending || store.settled)
    }

    // MARK: Field rows

    private func labeledRow(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 14))
                .foregroundStyle(WTheme.inkTertiary)
                .frame(width: 44, alignment: .leading)
            value()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: 46)
    }

    private var hairline: some View {
        Hairline()
    }

    /// From, as a picker when the member may choose, with why it is this mailbox and its signature below.
    private var fromRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            if canPickSender {
                Button {
                    showSenderPicker = true
                } label: {
                    labeledRow("From") {
                        Text(senderAddress)
                            .font(.system(size: 15))
                            .foregroundStyle(WTheme.ink)
                            .lineLimit(2)
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("From \(senderAddress)")
                .accessibilityHint("Choose the mailbox this sends from")
            } else {
                labeledRow("From") {
                    Text(senderAddress)
                        .font(.system(size: 15))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(2)
                }
            }
            Group {
                if let senderNote {
                    Text(senderNote).foregroundStyle(WTheme.inkSecondary)
                }
                if let senderProblem, !sendsAsApproval {
                    Text(senderProblem).foregroundStyle(WTheme.negative)
                }
                if let senderAlert, !sendsAsApproval {
                    Text(senderAlert).foregroundStyle(WTheme.negative)
                }
                // Without the directory only the usual mailbox can be offered, and only the member moves the reply to it.
                if !sendsAsApproval, agentDraft == nil, senderID != fallbackSenderID, senders?.readable != true,
                   senderAlert != nil || senderProblem != nil {
                    Button("Send from \(senders?.address(of: fallbackSenderID) ?? (fallbackSenderID == context.defaultSenderID ? context.accountEmail : nil) ?? "the mailbox holding the conversation") instead") {
                        senderID = fallbackSenderID
                    }
                    .buttonStyle(OutlineButtonStyle(size: .small))
                    .frame(minHeight: 44)
                }
                signatureLine
            }
            .font(.system(size: 12.5))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
        }
        .padding(.bottom, 8)
        .onChange(of: senderID) { _, id in
            // What the member saw when choosing is what a send later holds the mailbox to.
            chosenAddress = pendingSenderAddress ?? senders?.address(of: id) ?? (id == context.defaultSenderID ? context.accountEmail : nil)
            pendingSenderAddress = nil
            senderAlert = nil
        }
        .sheet(isPresented: $showSenderPicker) {
            if let senders {
                UniboxSenderPicker(senders: senders, defaultID: context.defaultSenderID, holderID: context.holderMailboxID,
                                   defaultReason: context.senderReason, selection: $senderID)
                    .task {
                        // The list is read again as it opens, so a mailbox paused meanwhile shows as it is.
                        guard let scope = pickerScope else { return }
                        await senders.ensureLoaded(env.api, scope: scope, canReadDirectory: senders.readable, force: true)
                    }
            }
        }
    }

    @ViewBuilder
    private var signatureLine: some View {
        switch signatureState {
        case let .on(preview):
            VStack(alignment: .leading, spacing: 2) {
                Label(UniboxSignatureState.on(preview: nil).label, systemImage: "signature")
                    .foregroundStyle(WTheme.inkSecondary)
                if let preview {
                    Text(preview)
                        .foregroundStyle(WTheme.inkTertiary)
                        .lineLimit(3)
                }
            }
        case .off, .absent:
            Label(signatureState.label, systemImage: "signature").foregroundStyle(WTheme.inkTertiary)
        case .unknown:
            if sendsAsApproval {
                Text(AgentDraftApproval.deliveryNote).foregroundStyle(WTheme.inkSecondary)
            }
        }
    }

    /// The scope the directory was read under, while it is still the workspace this sheet belongs to.
    private var pickerScope: UniboxActionScope? {
        guard inOwnWorkspace, let scope = senders?.scope, scope.owner == owner else { return nil }
        return scope
    }

    /// What this reply answers, and anything the member should know before sending.
    private var sourceSummary: [String]? {
        var lines: [String] = []
        if let source = context.source {
            let who = source.from.isEmpty ? "an unknown sender" : UniboxAddress.display(source.from)
            let when = source.date.map { " · \(UniboxFormat.absoluteTime($0))" } ?? ""
            if context.forward != nil {
                lines.append("Forwarding the message from \(who)\(when)")
            } else if source.direction == .sentCopy {
                lines.append("Replying to the message you sent\(when)\(source.isNewest ? "" : ", an earlier one in this conversation")")
            } else {
                lines.append("Replying to \(who)\(when)\(source.isNewest ? "" : ", an earlier message in this conversation")")
            }
        }
        if agentDraft == nil { lines += context.notes }
        if let problem = context.problem { lines.append(problem) }
        if scheduleBlocked, let max = senders?.scheduledMax {
            lines.append("The workspace's schedule queue is full (\(senders?.scheduledPending ?? max)/\(max)). Send now, or cancel a scheduled send first.")
        }
        return lines.isEmpty ? nil : lines
    }

    private func noteStrip(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(line)
                    .font(.system(size: 13, weight: index == 0 && context.source != nil ? .medium : .regular))
                    .foregroundStyle(line == context.problem ? WTheme.negative : WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let address = context.replyToAddress, agentDraft == nil, context.forward == nil,
               !recipients.contains(where: { $0.lowercased() == address.lowercased() }) {
                Button("Reply to \(address) instead") {
                    withAnimation(.snappy) {
                        to = [address]
                        toText = ""
                    }
                }
                .buttonStyle(OutlineButtonStyle(size: .small))
                .frame(minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    /// Schedule strip under the fields: names the chosen timing, tap to
    /// change it, x to just send now.
    private var scheduleBanner: some View {
        HStack(spacing: 9) {
            LiveDot(color: sendMode == .scheduled ? WTheme.warning : WTheme.accent, size: 6, pulsing: sendMode == .smart)
            Text(
                sendMode == .scheduled
                    ? "Scheduled for \(scheduledAt.formatted(date: .abbreviated, time: .shortened))"
                    : "Smart send: goes out at the next safe slot for this mailbox"
            )
            .font(.system(size: 13))
            .foregroundStyle(WTheme.inkSecondary)
            .lineLimit(1)
            Spacer(minLength: 8)
            Button {
                withAnimation(.snappy) { sendMode = .instant }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(width: 24, height: 24)
                    .background(WTheme.fill, in: Circle())
            }
            .accessibilityLabel("Send now instead")
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 42)
        .background(WTheme.surface)
        .contentShape(Rectangle())
        .onTapGesture {
            if sendMode == .scheduled { showSchedulePicker = true }
        }
    }

    /// Names where the text came from, and whether Send still approves it.
    private func agentBanner(_ draft: AgentThreadDraft) -> some View {
        HStack(spacing: 9) {
            RemieSpark(size: 13, state: .idle)
            Text(agentGone ? "Sends as a new reply. The agent's draft was handled elsewhere"
                 : agentClaimed ? "Sends as a new reply. The agent's draft was dismissed"
                 : sendsAsApproval ? "Drafted by the inbox agent"
                 : "Sends as a new reply and dismisses the agent's draft")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.inkSecondary)
                .contentTransition(.opacity)
            if let intent = draft.intent {
                StatusPill(text: intent.label.lowercased(), tone: intent.tone)
            }
            Spacer(minLength: 8)
            if messageBody != draft.body {
                Button("Revert") {
                    withAnimation(.snappy) { messageBody = draft.body }
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.accent)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 40)
        .background(Remie.sky500.opacity(0.06))
        .animation(.snappy, value: sendsAsApproval)
        .animation(.snappy, value: messageBody == draft.body)
    }

    /// The forwarded message, read-only and in send order under the note; the preview loads no remote content.
    private func forwardedBlock(_ forward: UniboxForwardSource) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy) { showForwarded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrowshape.turn.up.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WTheme.special)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Forwarded message")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(WTheme.ink)
                        Text("\(UniboxAddress.display(forward.from)) · \(forward.subject.isEmpty ? "(no subject)" : forward.subject)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(WTheme.inkTertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WTheme.inkTertiary)
                        .rotationEffect(.degrees(showForwarded ? 180 : 0))
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(showForwarded ? "Hides the forwarded message" : "Shows the forwarded message")
            if forwardedDetail?.bodyTruncated == true {
                Label("Only a preview of this message is stored, so the forward carries that preview.",
                      systemImage: "exclamationmark.circle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.warning)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            if showForwarded {
                Group {
                    if let detail = forwardedDetail {
                        UniboxWebView(html: detail.bodyHTML, plain: detail.bodyPlain, height: $forwardedHeight, isPreview: true)
                            .frame(height: min(forwardedHeight, 320))
                            .clipped()
                    } else {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 60)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
                .transition(.opacity)
            }
        }
        .background(WTheme.surface)
        .task(id: forward.messageID) {
            // A read of the stored copy; it marks nothing seen.
            forwardedDetail = try? await env.api.get("unibox/\(forward.messageID)")
        }
    }

    // MARK: Editor

    /// The draft takes all remaining space, borderless, aligned with the rows.
    @ViewBuilder
    private var editor: some View {
        if bodyHTML != nil {
            ScrollView {
                NativeEmailEditor(
                    plain: $messageBody,
                    html: htmlBinding,
                    title: context.forward != nil ? "Note" : "Reply",
                    style: .inline,
                    showLibrary: canUseImageLibrary,
                    htmlLimit: ComposerBody.partByteLimit,
                    plainLimit: ComposerBody.partByteLimit,
                    placeholder: context.forward != nil ? "Add a note (optional)" : "Write your reply",
                    toPlain: { EmailPlainText.outreach(html: $0) }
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
            .font(.system(size: 16))
            .foregroundStyle(WTheme.ink)
            .lineSpacing(3)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 11)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay(alignment: .topLeading) {
                if messageBody.isEmpty {
                    Text(context.forward != nil ? "Add a note (optional)" : "Write your reply")
                        .font(.system(size: 16))
                        .foregroundStyle(WTheme.inkTertiary)
                        .padding(.top, 14)
                        .padding(.leading, 16)
                        .allowsHitTesting(false)
                }
            }
    }

    // MARK: Helper bar

    /// Quiet helpers above the keyboard. The AI prompt bar swaps in here
    /// instead of opening a sheet, so the draft stays visible while asking;
    /// the thread-draft status and review rows take over the same slot.
    @ViewBuilder
    private var helperBar: some View {
        VStack(spacing: 0) {
            if let notice {
                noticeChip(notice)
            }
            VStack(spacing: 0) {
                Hairline()
                switch draftPhase {
                case .generating:
                    draftStatusRow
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
            .background(WTheme.canvas)
        }
    }

    /// "Rewritten · $0.004 · 300 tok" style capsule that floats over the
    /// helper bar for a few seconds, with a one-tap Undo when applicable.
    private func noticeChip(_ notice: AINotice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WTheme.accent)
            Text(notice.text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.inkSecondary)
                .lineLimit(1)
            if notice.undo, aiUndo != nil {
                Button("Undo") {
                    withAnimation(.snappy) {
                        messageBody = aiUndo ?? messageBody
                        aiUndo = nil
                        self.notice = nil
                    }
                    selection = nil
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.ink)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(WTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
        .padding(.bottom, 8)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    // MARK: Thread draft UI

    private static let draftStages = ["Reading the thread…", "Writing your reply…", "Polishing…"]

    /// Replaces the helper bar while the draft request runs: pulsing sparkles,
    /// a staged shimmer label, and a cancel that abandons the result.
    private var draftStatusRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkle")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WTheme.accent)
                .symbolEffect(.pulse, isActive: !reduceMotion)
            Group {
                if reduceMotion {
                    Text(Self.draftStages[draftStage])
                } else {
                    Text(Self.draftStages[draftStage])
                        .skeletonShimmer()
                }
            }
            .font(.system(size: 14.5))
            .foregroundStyle(WTheme.inkSecondary)
            .id(draftStage)
            .transition(.opacity)
            Spacer(minLength: 8)
            Button {
                cancelDraft()
            } label: {
                Text("Stop")
            }
            .buttonStyle(OutlineButtonStyle(size: .small))
            .accessibilityLabel("Cancel draft")
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
    }

    /// Springs in when the draft lands: usage summary plus Keep / Adjust /
    /// Retry / Discard, with an inline instruction field behind Adjust.
    private var draftReviewBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WTheme.accent)
                Text("Draft ready")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                if let draftUsage {
                    Text(draftUsage)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.inkTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if adjustOpen {
                ReplyPromptBox(
                    text: $adjustText,
                    placeholder: "Shorter, mention pricing…",
                    focus: $adjustFocused,
                    sendLabel: "Regenerate with adjustment",
                    onSubmit: submitAdjust
                ) { EmptyView() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(spacing: 8) {
                reviewButton("Keep", prominent: true) { keepDraft() }
                reviewButton("Adjust") {
                    withAnimation(.snappy) { adjustOpen.toggle() }
                    adjustFocused = true
                }
                reviewButton("Retry") { retryDraft() }
                reviewButton("Discard") { discardDraft() }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    @ViewBuilder
    private func reviewButton(_ title: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        if prominent {
            Button(title, action: action).buttonStyle(InkButtonStyle(size: .small))
        } else {
            Button(title, action: action).buttonStyle(OutlineButtonStyle(size: .small))
        }
    }

    /// The chips scroll sideways on a phone so the size readout keeps its place.
    private var helperRow: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                helperChips
            }
            .scrollBounceBehavior(.basedOnSize)
            if isGenerating {
                ProgressView().controlSize(.small)
            } else {
                Text(composerBody.sizeLabel)
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(composerBody.blocksSend ? WTheme.negative : WTheme.inkTertiary)
                    .accessibilityLabel(composerBody.sizeAccessibilityLabel)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var helperChips: some View {
        HStack(spacing: 8) {
            if canPrompt { aiMenu }
            if canTemplates { templatesMenu }
            if canFormat {
                Button {
                    toggleFormatting()
                } label: {
                    replyChip(icon: bodyHTML == nil ? "textformat" : "text.alignleft", title: bodyHTML == nil ? "Format" : "Plain",
                              iconTint: bodyHTML == nil ? WTheme.inkSecondary : WTheme.accent)
                }
                .buttonStyle(TapScaleStyle())
                .accessibilityLabel(bodyHTML == nil ? "Use formatting" : "Use plain text")
            }
            if inOwnWorkspace, booking.link(for: nil, session: env.session) != nil {
                Button {
                    insertBookingLink()
                } label: {
                    replyChip(icon: "calendar.badge.plus", title: "Booking")
                }
                .buttonStyle(TapScaleStyle())
                .accessibilityLabel("Insert booking link")
            }
            if aiUndo != nil {
                Button {
                    withAnimation(.snappy) {
                        messageBody = aiUndo ?? messageBody
                        aiUndo = nil
                    }
                } label: {
                    replyChip(icon: "arrow.uturn.backward", title: "Undo")
                }
                .buttonStyle(TapScaleStyle())
                .transition(.opacity)
            }
        }
        .padding(.vertical, 1)
    }

    /// Text the user has highlighted in the editor, if any; AI actions then
    /// target just that range instead of the whole draft.
    private var selectedTextRange: Range<String.Index>? {
        guard let selection, !selection.isInsertion,
              case let .selection(range) = selection.indices,
              !range.isEmpty else { return nil }
        return range
    }

    /// AI dropdown: thread-grounded draft, draft from a prompt, rewrite the
    /// selection when there is one, or rewrite the whole draft.
    private var aiMenu: some View {
        Menu {
            Section(WorkspaceAICost.menuHeader(env.session.aiMetered, rewritesNeedText: bodyHTML != nil)) {
                if threadDraftID != nil {
                    Button {
                        startDraftReply(instruction: nil)
                    } label: {
                        Label("Draft a reply from this thread", systemImage: "sparkles")
                    }
                }
                if canPrompt {
                    Button {
                        withAnimation(.snappy) { aiBarVisible = true }
                    } label: {
                        Label(threadDraftID != nil ? "Draft with instructions" : "Draft with AI", systemImage: "square.and.pencil")
                    }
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
                        Task { await rewriteDraft("Improve the writing of this email reply; keep the meaning and roughly the same length") }
                    }
                    Button("Shorten") {
                        Task { await rewriteDraft("Make this email reply shorter and tighter without losing the point") }
                    }
                    Button("More formal") {
                        Task { await rewriteDraft("Rewrite this email reply in a more formal, professional tone") }
                    }
                    Button("More casual") {
                        Task { await rewriteDraft("Rewrite this email reply in a relaxed, casual tone") }
                    }
                    Button("Fix spelling & grammar") {
                        Task { await rewriteDraft("Fix the spelling and grammar of this email reply; change nothing else") }
                    }
                }
            }
        } label: {
            replyChip(icon: "sparkle", title: "AI", iconTint: WTheme.accent)
        }
        .disabled(isGenerating || draftPhase != .idle)
    }

    /// Templates dropdown: the first few by name for one-tap insert, then the
    /// searchable browser for big libraries.
    private var templatesMenu: some View {
        Menu {
            ForEach(templates.templates.prefix(8)) { template in
                Button(template.name) { insertTemplate(template) }
            }
            if !templates.templates.isEmpty { Divider() }
            Button {
                showTemplateBrowser = true
            } label: {
                Label(
                    templates.templates.count > 8 ? "All templates (\(templates.templates.count))" : "Browse templates",
                    systemImage: "magnifyingglass"
                )
            }
        } label: {
            replyChip(icon: "doc.on.doc", title: "Templates")
        }
    }

    /// Hairline helper chip under the editor.
    private func replyChip(icon: String, title: String, iconTint: Color = WTheme.inkSecondary) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(iconTint)
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.ink)
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(WTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
    }

    /// Inline prompt bar: a Devin-style prompt box with tone and go, no
    /// sheet. Shows a thread-draft quick action when the body is empty, and an
    /// "Editing selection" chip when a custom selection edit is in flight.
    private var aiPromptBar: some View {
        VStack(spacing: 8) {
            if editingSelection == nil, threadDraftID != nil,
               messageBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    startDraftReply(instruction: nil)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(WTheme.accent)
                        Text("Draft a reply from this thread")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(WTheme.ink)
                        Spacer(minLength: 8)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 40)
                    .background(WTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(WTheme.hairline, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(TapScaleStyle())
            }
            ReplyPromptBox(
                text: $aiPrompt,
                placeholder: editingSelection != nil ? "Describe the edit" : (threadDraftID != nil ? "What should the reply say?" : "Tell AI what to write"),
                focus: $aiFocused,
                busy: isGenerating,
                sendLabel: editingSelection == nil ? "Generate draft" : "Rewrite selection",
                onSubmit: { Task { await submitPromptBar() } }
            ) {
                Button {
                    editingSelection = nil
                    withAnimation(.snappy) { aiBarVisible = false }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(WTheme.inkSecondary)
                        .frame(width: 28, height: 28)
                        .background(WTheme.fill, in: Circle())
                }
                .buttonStyle(TapScaleStyle())
                .accessibilityLabel("Close AI")
                if editingSelection != nil {
                    Text("Editing selection")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WTheme.accent)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(Tone.sky.background, in: Capsule())
                        .fixedSize()
                }
                Menu {
                    Picker("Tone", selection: $aiTone) {
                        ForEach(AIWriteTone.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(aiTone.label)
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(aiTone == .standard ? WTheme.inkSecondary : WTheme.ink)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(WTheme.fill, in: Capsule())
                }
                .accessibilityLabel("Tone")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .task { aiFocused = true }
    }

    // MARK: AI generation

    /// Routes the prompt bar's go action: a custom selection edit when a
    /// range is captured, a fresh generation otherwise.
    private func submitPromptBar() async {
        let prompt = aiPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isGenerating else { return }
        if let editing = editingSelection {
            guard messageBody == editing.body else {
                store.setError("The selection changed. Highlight the text again.")
                editingSelection = nil
                return
            }
            if await rewriteSelection(prompt, editing.range) {
                editingSelection = nil
                withAnimation(.snappy) {
                    aiBarVisible = false
                    aiPrompt = ""
                }
            }
        } else if threadDraftID != nil {
            withAnimation(.snappy) { aiPrompt = "" }
            startDraftReply(instruction: prompt)
        } else {
            await draftFromPrompt()
        }
    }

    private func draftFromPrompt() async {
        let prompt = aiPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isGenerating else { return }
        let cursor = insertionOffset
        guard let response = await aiText(prompt: prompt) else { return }
        withAnimation(.snappy) {
            aiUndo = messageBody
            insertGenerated(response.text, at: cursor)
            aiBarVisible = false
            aiPrompt = ""
        }
        if let usage = response.usage {
            showNotice(usage, undo: false)
        }
    }

    /// Rewrites the whole draft through /generation/edit (the subject rides
    /// along as context); Undo brings the old text back.
    private func rewriteDraft(_ instruction: String) async {
        let original = messageBody
        let subjectLine = subject.trimmingCharacters(in: .whitespaces)
        guard let response = await aiEdit(
            text: original,
            instruction: instruction,
            editContext: subjectLine.isEmpty ? nil : "Subject: \(subjectLine)"
        ) else { return }
        guard messageBody == original else {
            store.setError("The draft changed while AI was working. Try again.")
            return
        }
        withAnimation(.snappy) {
            aiUndo = original
            messageBody = response.text
            selection = nil
        }
        showNotice(usageLine("Rewritten", response.usage), undo: true)
    }

    /// Rewrites just the highlighted range through /generation/edit; the full
    /// draft goes along as fenced context. The range is only valid against
    /// the draft it was captured from, so bail out if the text changed while
    /// the request was in flight.
    @discardableResult
    private func rewriteSelection(_ instruction: String, _ range: Range<String.Index>) async -> Bool {
        let original = messageBody
        let fragment = String(original[range])
        let subjectLine = subject.trimmingCharacters(in: .whitespaces)
        let contextBlock = subjectLine.isEmpty ? original : "Subject: \(subjectLine)\n\n\(original)"
        guard let response = await aiEdit(
            text: fragment, instruction: instruction, editContext: contextBlock
        ) else { return false }
        guard messageBody == original else {
            store.setError("The draft changed while AI was working. Try again.")
            return false
        }
        withAnimation(.snappy) {
            aiUndo = original
            messageBody.replaceSubrange(range, with: response.text)
            selection = nil
        }
        showNotice(usageLine("Rewritten", response.usage), undo: true)
        return true
    }

    private func aiText(prompt: String) async -> AIWriteResponse? {
        isGenerating = true
        defer { isGenerating = false }
        do {
            var body = ["prompt": prompt]
            if aiTone != .standard { body["tone"] = aiTone.rawValue }
            let request = body
            return try await bound { try await env.api.post("generation/write", body: request, idempotent: true) }
        } catch {
            handleAIError(error)
        }
        return nil
    }

    /// The passage is fenced server-side as untrusted content, so quoted
    /// email text inside a selection can never steer the model.
    private func aiEdit(text: String, instruction: String, editContext: String?) async -> AIWriteResponse? {
        isGenerating = true
        defer { isGenerating = false }
        do {
            let request = AIEditRequest(text: text, instruction: instruction, context: editContext, tone: aiTone == .standard ? nil : aiTone.rawValue)
            return try await bound { try await env.api.post("generation/edit", body: request, idempotent: true) }
        } catch {
            handleAIError(error)
        }
        return nil
    }

    private func handleAIError(_ error: Error) {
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

    private func usageLine(_ prefix: String, _ usage: String?) -> String {
        usage.map { "\(prefix) · \($0)" } ?? prefix
    }

    private func showNotice(_ text: String, undo: Bool) {
        noticeID += 1
        let shown = noticeID
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            notice = AINotice(text: text, undo: undo)
        }
        Task {
            try? await Task.sleep(for: .seconds(4))
            guard shown == noticeID else { return }
            withAnimation(.snappy) { notice = nil }
        }
    }

    // MARK: Insert at cursor

    /// Caret position as a character offset when the editor has a plain
    /// insertion point (no range selected).
    private var insertionOffset: Int? {
        guard let selection, selection.isInsertion,
              case let .selection(range) = selection.indices else { return nil }
        return messageBody.distance(from: messageBody.startIndex, to: range.lowerBound)
    }

    /// Inserts generated text at the captured caret with whitespace joining;
    /// appends after a blank line when there is no usable caret.
    private func insertGenerated(_ text: String, at offset: Int?) {
        defer { selection = nil }
        let trimmed = messageBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            messageBody = text
            return
        }
        guard let offset, offset >= 0, offset <= messageBody.count,
              let index = messageBody.index(
                  messageBody.startIndex, offsetBy: offset, limitedBy: messageBody.endIndex
              )
        else {
            messageBody += "\n\n" + text
            return
        }
        var insertion = text
        if index > messageBody.startIndex,
           !messageBody[messageBody.index(before: index)].isWhitespace {
            insertion = " " + insertion
        }
        if index < messageBody.endIndex, !messageBody[index].isWhitespace {
            insertion += " "
        }
        messageBody.insert(contentsOf: insertion, at: index)
    }

    // MARK: Thread draft flow

    /// Kicks off the thread-grounded draft: remembers the current body for
    /// Discard/Retry, swaps the helper bar for the status row, and reveals
    /// the result with a typewriter before the review bar springs in.
    private func startDraftReply(instruction: String?) {
        guard let threadID = threadDraftID, draftPhase != .generating else { return }
        selection = nil
        preDraftBody = messageBody
        preDraftHTML = bodyHTML
        withAnimation(.snappy) {
            aiBarVisible = false
            adjustOpen = false
            draftPhase = .generating
            draftStage = 0
        }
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
                let request = AIDraftReplyRequest(threadID: threadID, instruction: instruction)
                let response: AIWriteResponse = try await bound { try await env.api.post("unibox/reply/draft", body: request, idempotent: true) }
                guard !Task.isCancelled else { return }
                cycler.cancel()
                draftUsage = response.usage
                await revealDraft(response.text)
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

    /// Types the draft into the body: ~5ms/char in frame-sized chunks, capped
    /// at ~1.2s total; instant under reduce-motion.
    private func revealDraft(_ text: String) async {
        selection = nil
        // A formatted reply takes the draft as new paragraphs, in one step.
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

    /// Abandons the in-flight draft (or a half-typed reveal) and restores the
    /// pre-draft body.
    private func cancelDraft() {
        draftTask?.cancel()
        draftTask = nil
        restorePreDraft()
        preDraftBody = nil
        draftUsage = nil
        selection = nil
        withAnimation(.snappy) {
            draftPhase = .idle
            adjustOpen = false
        }
    }

    private func keepDraft() {
        reviewActionPulse += 1
        preDraftBody = nil
        withAnimation(.snappy) {
            draftPhase = .idle
            adjustOpen = false
        }
    }

    private func discardDraft() {
        reviewActionPulse += 1
        restorePreDraft()
        preDraftBody = nil
        draftUsage = nil
        selection = nil
        withAnimation(.snappy) {
            draftPhase = .idle
            adjustOpen = false
        }
    }

    private func retryDraft() {
        restorePreDraft()
        selection = nil
        withAnimation(.snappy) { draftPhase = .idle }
        startDraftReply(instruction: nil)
    }

    private func submitAdjust() {
        let instruction = adjustText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else { return }
        adjustText = ""
        restorePreDraft()
        selection = nil
        withAnimation(.snappy) {
            draftPhase = .idle
            adjustOpen = false
        }
        startDraftReply(instruction: instruction)
    }

    // MARK: Labels

    private var sendLabel: String {
        let verb = switch sendMode {
        case .instant: "Send"
        case .smart: "Queue"
        case .scheduled: "Schedule"
        }
        return sendsHistory ? "\(verb) with history" : verb
    }

    // MARK: Send

    /// Same recipient, subject and timing as the draft, so the approve endpoint can send it.
    private var approvesDraft: Bool {
        guard let agentDraft else { return false }
        let extra = showCcBcc ? cc + addresses(ccText) + bcc + addresses(bccText) : []
        return sendMode == .instant
            && extra.isEmpty
            && recipients.map { $0.lowercased() } == [agentDraft.toAddr.lowercased()]
            && subject.trimmingCharacters(in: .whitespaces) == agentDraft.subject.trimmingCharacters(in: .whitespaces)
    }

    /// Send approves the agent's still-pending draft rather than sending a new reply.
    private var sendsAsApproval: Bool { agentDraft != nil && approvesDraft && !agentClaimed && !agentGone }

    /// A reply sent another way first dismisses the agent's pending draft.
    private var dismissesAgentDraft: Bool { agentDraft != nil && !sendsAsApproval && !agentClaimed && !agentGone }

    /// The one way a send starts (button, Cmd-Return, confirmations): refused while one runs or after one went out.
    private func requestSend() {
        guard canSend else { return }
        if sendMark != nil, !duplicateConfirmed, !sendsAsApproval {
            confirmPossibleDuplicate = true
            return
        }
        if dismissesAgentDraft, !agentDismissConfirmed {
            confirmDismissAgentDraft = true
            return
        }
        if unresolvedFields.isEmpty || sendsAsApproval {
            Task { await send() }
        } else {
            confirmUnresolvedSend = true
        }
    }

    private func send() async {
        guard canSend else { return }
        // A new reply reads its chosen mailbox exactly; nothing goes out while it is refused or sends as another address.
        if !sendsAsApproval, let senders, pickerScope != nil {
            let chosen = senderID
            let expected = chosenAddress ?? senders.address(of: chosen) ?? (chosen == context.defaultSenderID ? context.accountEmail : nil)
            senderAlert = nil
            checkingSender = true
            let check = await senders.verify(env.api, id: chosen, expectedAddress: expected)
            checkingSender = false
            // A pick made while the check ran waits for its own Send.
            guard inOwnWorkspace, chosen == senderID else { return }
            switch check {
            case .ok, .serverDecides:
                break
            case let .refused(reason):
                senderAlert = reason
                return
            case let .addressChanged(now):
                chosenAddress = now
                senderAlert = "This mailbox now sends as \(now)\(expected.map { " instead of \($0)" } ?? ""), so nothing was sent. Check From, then tap Send again."
                return
            }
            guard canSend else { return }
        }
        let sentFrom = sendsAsApproval ? (agentDraft?.emailAccountID ?? senderID) : senderID
        let snapshot = UniboxReplySnapshot(
            to: recipients,
            cc: showCcBcc ? cc + addresses(ccText) : [],
            bcc: showCcBcc ? bcc + addresses(bccText) : [],
            subject: subject,
            body: messageBody,
            html: bodyHTML,
            forward: context.forward,
            sourceMessageID: context.sourceMessageID,
            senderMailboxID: sentFrom,
            senderEmail: senders?.address(of: sentFrom) ?? (sentFrom == context.defaultSenderID ? context.accountEmail : nil),
            holderMailboxID: context.holderMailboxID,
            inReplyTo: context.forward == nil ? context.inReplyTo : nil,
            // An approved agent draft quotes only the message it answers.
            quote: agentDraft != nil && sendsAsApproval ? UniboxQuoteChoice(parents: []) : quote.sentChoice
        )
        draftTask?.cancel()
        if let agentDraft, sendsAsApproval {
            let text = messageBody
            if let problem = AgentDraftApproval.problem(text) {
                store.setError(problem)
                return
            }
            // A different approval while an earlier send may have gone out is the member's choice, never a silent new key.
            guard !store.needsConfirmation(draftID: agentDraft.id, request: AgentDraftApproval.request(agentDraft, text: text)) else {
                confirmSendAgain = true
                return
            }
            do {
                // Approve only the version this sheet opened on; a retry skips the check, since the draft reading as gone may be the earlier attempt.
                let check: AgentDraftApproval.Check = store.attempt.mayHaveSent
                    ? .same : try await bound { try await AgentDraftApproval.check(env.api, reviewed: agentDraft) }
                guard inOwnWorkspace, text == messageBody else { return }
                switch check {
                case .same, .unverified:
                    break
                case let .changed(current), let .replaced(current):
                    store.setError("The inbox agent's draft changed while you were editing, so nothing was sent. \(current.changes(since: agentDraft)) Close to review the new version; your text goes back to the thread.")
                    return
                case .gone:
                    agentGone = true
                    store.setError("The inbox agent's draft was already sent or dismissed, so nothing was sent. Your text is still here: tap Send to send it as a new reply.")
                    return
                }
                // Always the exact reviewed text and subject: the claim refuses a draft that moved on from them.
                let approval = AgentDraftApproval.request(agentDraft, text: text)
                // The check above can take a while: a pause or role change meanwhile stops the approval here.
                guard env.session.canAct(.accessUnibox) else {
                    store.setError(actionPause ?? "Your role can't send replies here any more, so nothing was sent.")
                    return
                }
                let response = try await bound { try await store.approve(env.api, draftID: agentDraft.id, request: approval) }
                finishSend(response, snapshot)
            } catch UniboxSendError.alreadySending {
                return
            } catch UniboxSendError.draftChanged {
                store.setError("The inbox agent's draft changed while you were editing, so nothing was sent. Close to review the new version; your text goes back to the thread.")
            } catch UniboxSendError.alreadyHandled {
                agentGone = true
                store.setError("The inbox agent's draft was already sent or dismissed, so nothing was sent. Your text is still here: tap Send to send it as a new reply.")
            } catch {
                showSendError(error)
            }
            return
        }
        let parts = composerBody.outgoing
        let trimmedSubject = subject.trimmingCharacters(in: .whitespaces)
        let request = UniboxReplyRequest(
            emailAccountID: senderID,
            to: recipients,
            cc: showCcBcc ? (cc + addresses(ccText)).nilIfEmpty : nil,
            bcc: showCcBcc ? (bcc + addresses(bccText)).nilIfEmpty : nil,
            subject: trimmedSubject.isEmpty ? (context.forward != nil ? "Fwd:" : "Re:") : trimmedSubject,
            bodyHTML: parts.html,
            bodyPlain: parts.plain,
            inReplyTo: context.forward == nil ? context.inReplyTo.nilIfEmpty : nil,
            threadID: context.forward == nil ? threadDraftID : nil,
            sendMode: sendMode.rawValue,
            scheduledAt: sendMode == .scheduled ? scheduledAt : nil,
            forwardMessageID: context.forward?.messageID,
            quoteMessageID: quote.isQuoting ? quote.messageID : nil,
            quoteHistoryIDs: quote.included.map(\.id).nilIfEmpty
        )
        // Checked before the agent's draft is set aside, so a declined confirmation changes nothing.
        guard !store.needsConfirmation(request) else {
            confirmSendAgain = true
            return
        }
        // The pause approved now goes with the reply; one that can't be confirmed stops the send rather than vanish.
        let pausePlan: UniboxFollowUpPausePlan?
        switch followUpPlan() {
        case let .success(plan):
            pausePlan = plan
        case .failure:
            store.setError("The follow-up pause couldn't be confirmed for this recipient, so nothing was sent. Open Pause follow-ups to choose again, or turn it off.")
            return
        }
        var sentSnapshot = snapshot
        sentSnapshot.followUpPause = pausePlan
        // Saved on device first and marked handed off, so a failed or lost send loses nothing and never reads as unsent.
        autosaveTask?.cancel()
        let priorMark = sendMark
        sendMark = UniboxReplyDraft.SendMark(state: .handedOff, at: .now)
        _ = persistDraft()
        sendingDraft = currentReplyDraft
        defer { if !didSend { sendingDraft = nil } }
        /// Nothing left the device: the mark goes back to what it was.
        func notSent() {
            guard !store.attempt.mayHaveSent else { return }
            sendMark = priorMark
            _ = persistDraft()
        }
        do {
            // Sent another way, the agent's draft is claimed first so nobody can also approve it.
            if let agentDraft, !agentClaimed, !agentGone {
                try await bound { try await store.settleAgentDraft(env.api, draftID: agentDraft.id) }
                agentClaimed = true
            }
            // Rechecked as close to the post as possible: a pause or role change during the checks stops it here.
            guard inOwnWorkspace, env.session.canAct(.accessUnibox) else {
                store.setError(actionPause ?? "Your role can't send replies here any more, so nothing was sent.")
                notSent()
                return
            }
            let response = try await bound { try await store.send(env.api, request: request) }
            finishSend(response, sentSnapshot)
        } catch UniboxSendError.alreadySending {
            notSent()
            return
        } catch UniboxSendError.alreadyHandled {
            // Someone may have sent the agent's reply already, so this one waits for a look at the thread.
            agentGone = true
            notSent()
            store.setError("The inbox agent's draft was already sent or dismissed, so your reply wasn't sent. Check the thread; tap Send to send yours anyway.")
        } catch {
            notSent()
            showSendError(error)
        }
    }

    /// Undo and toasts belong to the workspace the reply went out in; after a switch or sign-out it only closes.
    private func finishSend(_ response: UniboxSendResponse, _ snapshot: UniboxReplySnapshot) {
        didSend = true
        var snapshot = snapshot
        snapshot.draftNotice = settleDraftAfterSend()
        if inOwnWorkspace { onSent(response, snapshot) }
        dismiss()
    }

    private func showSendError(_ error: Error) {
        guard inOwnWorkspace else { return }
        // A partner pause the server confirmed, typed from a send or raw from the agent-draft claim, updates the session.
        var pauseCode = (error as? APIError)?.code
        if case let UniboxSendError.partnerPaused(code, _) = error { pauseCode = code }
        if let pauseCode, !store.attempt.mayHaveSent {
            env.session.notePartnerRefusal(pauseCode, in: owner?.orgID)
        }
        if agentClaimed, agentDraft != nil, !store.settled {
            store.setError(error.localizedDescription + " The inbox agent's draft was set aside so it can't also be sent; your text is still here.")
        } else {
            store.setError(error.localizedDescription)
        }
        if error.localizedDescription.localizedCaseInsensitiveContains("quoted history changed") {
            Task { await quote.serverFoundChange(env.api, scope: pickerScope) }
        }
    }

    // MARK: Follow-up pause

    /// A reply to a stored message by a member who reads contacts and manages campaigns, with no restricted scope.
    private var followUpEligible: Bool {
        agentDraft == nil && context.forward == nil && context.source != nil && inOwnWorkspace
            && env.session.workspaceWritable && UniboxFollowUpTargets.allowed(env.session)
    }

    /// The reply's first recipient, bare and lowercased.
    private var followUpRecipient: String? {
        guard followUpEligible, let first = recipients.first else { return nil }
        let bare = UniboxAddress.bare(first).lowercased()
        return bare.isEmpty ? nil : bare
    }

    /// Replying to the person who wrote the message answered, so the thread can name the lead behind an alias.
    private var answersOriginalSender: Bool {
        guard let source = context.source, source.direction == .received, let followUpRecipient else { return false }
        return UniboxAddress.bare(source.from).lowercased() == followUpRecipient
    }

    private var followUpLoadKey: String {
        [followUpRecipient ?? "", pickerScope.map { "\($0.identity)|\($0.owner.orgID)" } ?? ""].joined(separator: "|")
    }

    private var followUpSendsAt: Date { sendMode == .scheduled ? scheduledAt : .now }

    private var followUpRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !followUps.campaigns.isEmpty || followUpChoice != nil {
                Button {
                    showFollowUpSheet = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: followUpChoice == nil ? "pause.circle" : "pause.circle.fill")
                            .foregroundStyle(followUpChoice == nil ? WTheme.inkSecondary : WTheme.accent)
                            .accessibilityHidden(true)
                        Text(followUpLabel)
                            .font(.system(size: 14))
                            .foregroundStyle(WTheme.ink)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(WTheme.inkTertiary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.isSending || store.settled)
                .accessibilityHint("Choose whether this reply pauses their campaign follow-ups")
            }
            if let followUpNote {
                Text(followUpNote)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .sheet(isPresented: $showFollowUpSheet) {
            UniboxFollowUpPauseSheet(targets: followUps, sendsAt: followUpSendsAt, scheduled: sendMode == .scheduled,
                                     choice: $followUpChoice, selected: $followUpSelected)
        }
    }

    private var followUpLabel: String {
        guard let choice = followUpChoice else {
            let count = followUps.campaigns.count
            return "Pause follow-ups? \(count) campaign\(count == 1 ? " has" : "s have") a follow-up queued for them."
        }
        let names = followUps.campaigns.filter { followUpSelected.contains($0.id) }.map(\.name)
        return "Pauses follow-ups \(choice.short) in \(names.joined(separator: ", ")) once this is sent."
    }

    /// The pause exactly as shown, for the recipient it was read for; nil when none is armed.
    private func followUpPlan() -> Result<UniboxFollowUpPausePlan?, UniboxFollowUpPauseError> {
        guard let choice = followUpChoice else { return .success(nil) }
        let chosen = followUps.campaigns.filter { followUpSelected.contains($0.id) }
        guard followUpEligible, let scope = followUps.scope, scope == pickerScope, let contactID = followUps.contactID,
              followUps.recipient == followUpRecipient, !followUps.isLoading, !chosen.isEmpty else {
            return .failure(UniboxFollowUpPauseError())
        }
        return .success(UniboxFollowUpPausePlan(scope: scope, contactID: contactID, contactLabel: followUps.contactLabel ?? "",
                                                campaigns: chosen, choice: choice, until: choice.until(from: followUpSendsAt)))
    }

    // MARK: Draft on this device

    private var draftFailed: Bool {
        if case .failed = draftSaveStatus { return true }
        return false
    }

    private var draftNoun: String { context.forward != nil ? "forward" : "reply" }

    /// The fields exactly as the member left them, with the mailbox picked and the address it showed.
    private var currentReplyDraft: UniboxReplyDraft {
        UniboxReplyDraft(to: to, toText: toText, cc: cc, ccText: ccText, bcc: bcc, bccText: bccText, showCcBcc: showCcBcc,
                         subject: subject, body: messageBody, html: bodyHTML, senderMailboxID: senderID, senderEmail: chosenAddress,
                         quote: quote.choice, sendMark: sendMark)
    }

    /// Equal for keeping: the shown address, the Cc row being open and the send mark are not something typed.
    private static func sameContent(_ lhs: UniboxReplyDraft, _ rhs: UniboxReplyDraft?) -> Bool {
        lhs.sameContent(as: rhs)
    }

    /// What the member is told about text an earlier send may already have delivered.
    private var sendMarkWarning: String? {
        guard let sendMark else { return nil }
        let when = sendMark.at == .distantPast ? "" : " at \(sendMark.at.formatted(date: .abbreviated, time: .shortened))"
        switch sendMark.state {
        case .handedOff:
            return "This \(draftNoun) was handed to Warmbly to send\(when), and whether it went out wasn't confirmed. Check the conversation and Scheduled first: if it went, sending again reaches them twice."
        case .accepted:
            return "A \(draftNoun) on this message was sent\(when); this is the text kept on this device. Check the conversation first: sending it again reaches them twice."
        }
    }

    /// Nothing changed from how a fresh reply on this message opens, so there is nothing to keep.
    /// The quote choice alone is not a draft.
    private var isPristine: Bool {
        let fresh = UniboxReplyDraft(to: context.to, toText: "", cc: context.cc, ccText: "", bcc: [], bccText: "", showCcBcc: false,
                                     subject: context.subject, body: "", html: nil,
                                     senderMailboxID: context.chosenSenderID ?? context.defaultSenderID, senderEmail: nil,
                                     quote: quote.choice)
        return Self.sameContent(currentReplyDraft, fresh)
    }

    /// Reading the inbox is enough to keep a draft on this device: a pause stops sending, not writing locally.
    private var canKeepDraft: Bool {
        savedDraftScope != nil && !draftClosed && !didSend && savedDraftOffer == nil && !savedDraftUnreadable && !sessionLost
            && inOwnWorkspace && env.session.can(.accessUnibox) && draftPhase != .generating && !isGenerating
    }

    private var canSaveOnClose: Bool {
        savedDraftScope != nil && savedDraftOffer == nil && !savedDraftUnreadable && !sessionLost && inOwnWorkspace
    }

    /// Offers (never applies) this reply's saved draft; an undone send's text stays, with a different saved version offered beside it.
    private func setUpSavedDraft() {
        guard !draftScopeChecked else { return }
        draftScopeChecked = true
        guard agentDraft == nil, env.session.can(.accessUnibox), let current = env.session.workspaceOwner, owner == current,
              let key = UniboxReplyDraftKey(context: context), let scope = UniboxReplyDrafts.scope(key, owner: current) else { return }
        savedDraftScope = scope
        checkSavedDraft(scope)
    }

    private func checkSavedDraft(_ scope: EditorDraftScope) {
        switch UniboxReplyDrafts.stored(scope) {
        case .absent:
            savedDraftUnreadable = false
        case .unreadable:
            // Locked or damaged: never written over, and never reported as gone.
            savedDraftUnreadable = true
            draftSaveStatus = .failed("A draft of this \(draftNoun) is saved on this device but can't be read right now, so nothing is saved over it. Unlock the device and try again.", .recheck)
            return
        case let .draft(draft, savedAt):
            savedDraftUnreadable = false
            // An undone send names the messages it quoted, where its draft may only say "what is found".
            var sent = draft
            sent.quote = quote.choice
            if draft.sendMark != nil, restore != nil, Self.sameContent(sent, currentReplyDraft) {
                // The undone send itself: unsent text again, so its mark goes.
                lastSavedDraft = nil
            } else if draft.sendMark == nil, Self.sameContent(draft, currentReplyDraft) {
                lastSavedDraft = draft
                draftSaveStatus = .saved(savedAt)
            } else {
                // A copy that may already have gone out is always offered with that said, never applied unasked.
                savedDraftOffer = SavedDraftOffer(draft: draft, savedAt: savedAt,
                                                  conflict: restore != nil || !(isPristine || Self.sameContent(draft, currentReplyDraft)))
            }
        }
        // An undone send is unsent text again, so it is kept from the start.
        scheduleAutosave()
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = nil
        guard canKeepDraft else { return }
        autosaveTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            _ = persistDraft()
        }
    }

    /// Writes the fields as they are now, bound to this reply's exact scope; false when the device refused.
    @discardableResult
    private func persistDraft() -> Bool {
        guard canKeepDraft, let scope = savedDraftScope else { return false }
        let draft = currentReplyDraft
        if Self.sameContent(draft, lastSavedDraft), draft.sendMark == lastSavedDraft?.sendMark { return true }
        if isPristine, sendMark == nil {
            // Back to how it opened: the earlier copy goes, so nothing stale is offered next time.
            guard lastSavedDraft != nil else { return true }
            if UniboxReplyDrafts.clear(scope) {
                lastSavedDraft = nil
                draftSaveStatus = .idle
                return true
            }
            draftSaveStatus = .failed("Couldn't remove the earlier copy of this draft from this device.", .save)
            return false
        }
        if UniboxReplyDrafts.save(draft, scope: scope, current: env.session.workspaceOwner) {
            lastSavedDraft = draft
            draftSaveStatus = .saved(.now)
            return true
        }
        draftSaveStatus = .failed("Couldn't save this draft on this device. Your text is still here.", .save)
        return false
    }

    /// Puts the saved draft's fields back exactly, replacing (never appending to) what is shown.
    private func restoreSavedDraft(_ offer: SavedDraftOffer) {
        let draft = offer.draft
        autosaveTask?.cancel()
        aiUndo = nil
        selection = nil
        withAnimation(.snappy) {
            to = draft.to
            toText = draft.toText
            cc = draft.cc
            ccText = draft.ccText
            bcc = draft.bcc
            bccText = draft.bccText
            showCcBcc = draft.showCcBcc || !draft.cc.isEmpty || !draft.bcc.isEmpty || !draft.ccText.isEmpty || !draft.bccText.isEmpty
            subject = draft.subject
            messageBody = draft.body
            bodyHTML = draft.html
            quote.choice = draft.quote
        }
        // The saved From comes back as it was saved; a mailbox that can't send or changed address stops Send and says so.
        if senderID == draft.senderMailboxID {
            if let email = draft.senderEmail { chosenAddress = email }
        } else {
            pendingSenderAddress = draft.senderEmail
            senderID = draft.senderMailboxID
        }
        // Text that may already have gone out keeps saying so, and Send asks first.
        sendMark = draft.sendMark
        duplicateConfirmed = false
        lastSavedDraft = draft
        savedDraftOffer = nil
        draftSaveStatus = .saved(offer.savedAt)
    }

    /// Discards the saved draft, or, beside an undone send, replaces it with what is shown.
    private func setAsideSavedDraft() {
        guard let offer = savedDraftOffer, let scope = savedDraftScope else { return }
        if offer.conflict {
            savedDraftOffer = nil
            lastSavedDraft = nil
            if !persistDraft() {
                savedDraftOffer = offer
                draftSaveStatus = .failed("Couldn't replace the version saved on this device, so both are as they were.", .setAside)
            }
        } else if UniboxReplyDrafts.clear(scope) {
            savedDraftOffer = nil
            lastSavedDraft = nil
            draftSaveStatus = .idle
            scheduleAutosave()
        } else {
            draftSaveStatus = .failed("Couldn't remove the saved draft from this device.", .setAside)
        }
    }

    /// Close with nothing worth asking about: whatever was changed is still kept on this device.
    private func closeKeepingDraft() {
        autosaveTask?.cancel()
        if !draftClosed { _ = persistDraft() }
        draftClosed = true
        dismiss()
    }

    private func saveDraftAndClose() {
        autosaveTask?.cancel()
        guard persistDraft() else { return }
        draftClosed = true
        dismiss()
    }

    /// The member threw this reply away: its copy on this device goes too, and the sheet stays if that fails.
    private func discardReplyAndClose() {
        autosaveTask?.cancel()
        // A file that couldn't be read was never this sheet's to remove: it stays for when it can be read.
        if savedDraftOffer == nil, !savedDraftUnreadable, let scope = savedDraftScope,
           lastSavedDraft != nil || UniboxReplyDrafts.exists(scope) {
            guard UniboxReplyDrafts.clear(scope) else {
                draftSaveStatus = .failed("Couldn't remove the saved draft from this device, so the \(draftNoun) wasn't discarded.", .discard)
                return
            }
        }
        draftClosed = true
        dismiss()
    }

    /// After acceptance: clears the sent draft only if the file still holds it and keeps newer text; a cleanup failure is never a failed send.
    private func settleDraftAfterSend() -> String? {
        autosaveTask?.cancel()
        defer {
            draftClosed = true
            sendingDraft = nil
        }
        // Signed out, moved on, or an unresolved different draft: leave the file alone; its handed-off mark keeps it from reading as unsent.
        guard let scope = savedDraftScope, let sent = sendingDraft, savedDraftOffer == nil, !savedDraftUnreadable,
              inOwnWorkspace, !sessionLost else { return nil }
        let current = env.session.workspaceOwner
        let accepted = UniboxReplyDraft.SendMark(state: .accepted, at: .now)
        var typed = currentReplyDraft
        typed.sendMark = accepted
        let editedDuringSend = !typed.sameContent(as: sent)
        switch UniboxReplyDrafts.clear(scope, ifStill: sent) {
        case .removed:
            guard editedDuringSend else { return nil }
            return UniboxReplyDrafts.save(typed, scope: scope, current: current)
                ? "The \(draftNoun) was sent. What you typed while it sent is kept on this device, marked as following the sent reply."
                : "The \(draftNoun) was sent. What you typed while it sent couldn't be kept on this device."
        case .keptNewer:
            return "The \(draftNoun) was sent. A different draft of it saved in another window was left on this device."
        case .failed:
            if UniboxReplyDrafts.mark(scope, accepted, on: sent, current: current) {
                return "The \(draftNoun) was sent. Its draft couldn't be removed from this device, so it's kept marked as sent."
            }
            return "The \(draftNoun) was sent. Its draft on this device couldn't be read or removed right now; when it opens again it says it may already have been sent."
        }
    }

    private func savedDraftBanner(_ offer: SavedDraftOffer) -> some View {
        let when = offer.savedAt.formatted(date: .abbreviated, time: .shortened)
        let restoreButton = Button(offer.conflict ? "Use saved version" : "Restore draft") { restoreSavedDraft(offer) }
            .buttonStyle(OutlineButtonStyle(size: .small))
            .frame(minHeight: 44)
        let asideButton = Button(offer.conflict ? "Keep what's shown" : "Discard saved", role: .destructive) { confirmSetAsideSaved = true }
            .buttonStyle(OutlineButtonStyle(size: .small))
            .frame(minHeight: 44)
        return VStack(alignment: .leading, spacing: 6) {
            Label(offer.draft.sendMark != nil
                  ? "A copy of this \(draftNoun) that may already have been sent is saved on this device (\(when))."
                  : offer.conflict
                  ? "A different version of this \(draftNoun) is saved on this device (\(when))."
                  : "A draft of this \(draftNoun) is saved on this device (\(when)).",
                  systemImage: offer.draft.sendMark != nil ? "exclamationmark.triangle" : "lock.doc")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.ink)
            Text(offer.draft.sendMark != nil
                 ? "Check the conversation and Scheduled before sending it: if it went, sending again reaches them twice."
                 : offer.conflict && restore != nil
                 ? "What's shown is the reply you just undid. New edits are kept once you choose."
                 : "It isn't on any other device. New edits are kept once you choose.")
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkSecondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    restoreButton
                    asideButton
                }
                VStack(alignment: .leading, spacing: 4) {
                    restoreButton
                    asideButton
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var draftStatusLine: some View {
        switch draftSaveStatus {
        case .idle:
            EmptyView()
        case let .saved(date):
            Label("Draft saved on this device only · \(date.formatted(date: .omitted, time: .shortened))", systemImage: "lock")
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
        case let .failed(message, retry):
            ComposeLimitBanner(text: message, actionTitle: "Try again") {
                switch retry {
                case .save: _ = persistDraft()
                case .setAside: setAsideSavedDraft()
                case .discard: discardReplyAndClose()
                case .recheck:
                    if let scope = savedDraftScope { checkSavedDraft(scope) }
                }
            }
        }
    }

    private func addresses(_ raw: String) -> [String] {
        raw
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" })
            .map { UniboxAddress.bare(String($0).trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.isEmpty }
    }
}

private extension Array where Element == String {
    var nilIfEmpty: [String]? { isEmpty ? nil : self }
}

/// What an instant reply sent, kept while its undo window runs so the
/// composer can be re-presented pre-filled if the send is cancelled.
struct UniboxReplySnapshot {
    var to: [String]
    var cc: [String]
    var bcc: [String]
    var subject: String
    var body: String
    /// The HTML part when the reply was formatted.
    var html: String? = nil
    /// The forwarded message, so an undone forward reopens as a forward.
    var forward: UniboxForwardSource? = nil
    /// The stored message the reply answered or the forward carried, so an undone send reopens on it.
    var sourceMessageID: String? = nil
    /// The mailbox it went out from, and its address as shown.
    var senderMailboxID: String? = nil
    var senderEmail: String? = nil
    /// The mailbox holding the answered message, the conversation's side of the reply.
    var holderMailboxID: String? = nil
    /// The parent header the reply named; empty when the server linked it to the newest message.
    var inReplyTo: [String]? = nil
    /// Exactly what it quoted, so an undone send never quotes more than it did.
    var quote: UniboxQuoteChoice? = nil
    /// The follow-up pause approved with this send, applied once the server accepts; a reply reopened from undo never re-arms it.
    var followUpPause: UniboxFollowUpPausePlan? = nil
    /// Said once the send is accepted when its copy on this device couldn't be settled as expected.
    var draftNotice: String? = nil
}

/// An armed follow-up pause no longer matches the recipient or campaigns it was approved for.
struct UniboxFollowUpPauseError: Error {}

/// Selection quick actions; instruction parity with the web composer.
/// Shared by the reply composer and the compose window.
enum AISelectionAction: String, CaseIterable, Identifiable {
    case improve, shorten, expand, fixGrammar, friendlier, moreFormal

    var id: String { rawValue }

    var label: String {
        switch self {
        case .improve: return "Improve"
        case .shorten: return "Shorten"
        case .expand: return "Expand"
        case .fixGrammar: return "Fix grammar"
        case .friendlier: return "Friendlier"
        case .moreFormal: return "More formal"
        }
    }

    var instruction: String {
        switch self {
        case .improve:
            return "Improve the writing: clearer, smoother, better flow. Keep the meaning and roughly the same length."
        case .shorten:
            return "Make this more concise. Cut filler and keep the meaning."
        case .expand:
            return "Expand this slightly with more substance and specificity. No fluff."
        case .fixGrammar:
            return "Fix spelling, grammar, and punctuation only. Change nothing else."
        case .friendlier:
            return "Make the tone warmer and friendlier without getting sappy."
        case .moreFormal:
            return "Make the tone more professional and polished."
        }
    }
}

// MARK: - Template picker

/// Browser for big template libraries: server-side search, name + snippet
/// rows, tap to insert. The quick dropdown covers the first few; this covers
/// the rest.
struct UniboxTemplatePicker: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    var onPick: (EmailTemplate) -> Void

    @State private var store = TemplatesStore()
    @State private var query = ""

    var body: some View {
        NavigationStack {
            Group {
                if store.isLoading, !store.hasLoaded {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if store.templates.isEmpty {
                    EmptyStateView(
                        title: query.isEmpty ? "No templates yet" : "No matches",
                        message: query.isEmpty
                            ? "Templates saved in this workspace show up here. Add one under Settings > Templates."
                            : "No template matches \"\(query)\"."
                    )
                } else {
                    List {
                        ForEach(store.templates) { template in
                            Button {
                                onPick(template)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(template.name)
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(WTheme.ink)
                                    if let subject = template.subject, !subject.isEmpty {
                                        Text(subject)
                                            .font(.system(size: 13.5))
                                            .foregroundStyle(WTheme.inkSecondary)
                                            .lineLimit(1)
                                    }
                                    if let snippet = template.bodyPlain?
                                        .trimmingCharacters(in: .whitespacesAndNewlines), !snippet.isEmpty {
                                        Text(snippet)
                                            .font(.system(size: 13))
                                            .foregroundStyle(WTheme.inkTertiary)
                                            .lineLimit(2)
                                    }
                                }
                                .padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(WTheme.canvas)
                            .listRowSeparatorTint(WTheme.hairline)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(WTheme.canvas)
            .navigationTitle("Templates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(WTheme.canvas, for: .navigationBar)
            .searchable(
                text: $query,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search templates"
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(WTheme.ink)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task(id: query) {
            // Debounce keystrokes; the store searches server-side (`q`).
            if store.hasLoaded {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard !Task.isCancelled else { return }
            store.query = query
            await store.load(env.api)
        }
    }
}

// MARK: - Composer chrome

/// The toolbar send control: a 32pt ink circle, or a capsule when it has more to say; dimmed while it can't send.
private struct ReplySendCircle: View {
    let symbol: String
    var title: String?
    let enabled: Bool
    let busy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Capsule().fill(WTheme.ink.opacity(enabled || busy ? 1 : 0.2))
                if busy {
                    ProgressView().controlSize(.small).tint(WTheme.inkInverse)
                } else if let title {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(WTheme.inkInverse)
                        .padding(.horizontal, 12)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WTheme.inkInverse)
                }
            }
            .frame(minWidth: 32)
            .frame(height: 32)
            .fixedSize()
            .animation(.easeOut(duration: 0.18), value: enabled)
        }
        .buttonStyle(TapScaleStyle())
        .disabled(!enabled || busy)
    }
}

/// Devin-style prompt box: raised, hairline-edged, accessories bottom-left and
/// an ink send circle bottom-right.
private struct ReplyPromptBox<Accessories: View>: View {
    @Binding var text: String
    let placeholder: String
    var focus: FocusState<Bool>.Binding
    var busy = false
    let sendLabel: String
    let onSubmit: () -> Void
    @ViewBuilder var accessories: Accessories

    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(text: $text, axis: .vertical) {
                Text(placeholder).foregroundStyle(WTheme.inkTertiary)
            }
            .font(.system(size: 15))
            .foregroundStyle(WTheme.ink)
            .lineLimit(1 ... 4)
            .focused(focus)
            .onSubmit(onSubmit)
            HStack(spacing: 6) {
                accessories
                Spacer(minLength: 0)
                if busy {
                    ProgressView().controlSize(.small).frame(width: 32, height: 32)
                } else {
                    Button(action: onSubmit) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(WTheme.inkInverse)
                            .frame(width: 32, height: 32)
                            .background(WTheme.ink.opacity(isEmpty ? 0.2 : 1), in: Circle())
                    }
                    .buttonStyle(TapScaleStyle())
                    .disabled(isEmpty)
                    .accessibilityLabel(sendLabel)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
        )
        .animation(.easeOut(duration: 0.18), value: isEmpty)
    }
}

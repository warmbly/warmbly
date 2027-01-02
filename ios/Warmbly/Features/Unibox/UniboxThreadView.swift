import SwiftUI
import UIKit

/// Pushed conversation view: a flat, full-width Gmail-style stack. Messages
/// share one background, separated by hairline dividers, connected by a left
/// rail between avatars with "Replying to" references resolved from
/// `In-Reply-To`; unread messages carry a sky dot. Tools live per message
/// (reply / copy / mark unread), with no bottom action bar. AI shows up as the
/// inbox agent's drafted reply at the foot, a one-tap drafted reply, and Remie.
struct UniboxThreadView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeDetail) private var closeDetail
    @Environment(\.threadReplyRequest) private var replyRequest

    @State private var store: UniboxThreadStore
    @State private var showComposer = false
    @State private var showLabelEditor = false
    @State private var showContactPanel = false
    @State private var cancelTarget: ScheduledSend?
    @State private var actionError: String?
    @State private var snoozed = false
    @State private var autoReplyConsumed = false
    /// Instant reply inside its undo window.
    @State private var undoSend: ReplyUndoSend?
    /// Composer fields to restore after an undo re-presents the sheet.
    @State private var restoreSnapshot: UniboxReplySnapshot?
    @State private var toast: String?
    @State private var toastPulse = 0
    /// Opens the composer already drafting a reply from the thread.
    @State private var composerAutoDraft = false
    @State private var composerAgentDraft: AgentThreadDraft?
    /// The agent's draft as the member reviewed it; the card's text is compared against this one.
    @State private var agentDraft: AgentThreadDraft?
    /// A newer server version that arrived while the member had edits; sending asks first.
    @State private var agentDraftNewer: AgentThreadDraft?
    @State private var agentDraftText = ""
    @State private var agentDraftBusy = false
    /// Edits kept after their draft was sent or dismissed elsewhere, so they can still go out as a reply.
    @State private var agentDraftOrphan: String?
    /// The text came back from the composer, so it is kept even when unchanged if the draft goes away.
    @State private var agentDraftKeep = false
    @State private var confirmDiscardDraft = false
    @State private var confirmSendNewer = false
    @State private var confirmApproveAgain = false
    /// Approves one draft id with a kept idempotency key, so a lost answer is never a second reply.
    @State private var approver = UniboxComposerStore()
    @State private var approverDraftID: String?
    /// The scope the open composer was presented in; text it hands back is kept only while it is still current.
    @State private var composerScope: UniboxActionScope?
    /// The pending re-approval was chosen against the newer version of the draft.
    @State private var approveAgainAcceptingNewer = false
    @State private var remiePrompt: AssistantLaunch?
    /// What the open composer answers or forwards, resolved from the message the member chose.
    @State private var presentedContext: UniboxComposeContext?
    /// Every loaded message with a reply or forward draft kept on this device, newest first, so each is found again.
    @State private var deviceDrafts: [DeviceDraft] = []
    /// Bumped to look for device drafts again (a composer closed); a look that lands late is dropped.
    @State private var deviceDraftRevision = 0
    @State private var deviceDraftProbe = 0
    /// What a reply's follow-up pause did, shown once no composer covers the thread.
    @State private var followUpNotice: String?

    private struct DeviceDraft: Equatable, Hashable {
        var messageID: String
        var kind: UniboxReplyDraftKey.Kind
    }

    private struct DeviceDraftRow: Identifiable {
        let draft: DeviceDraft
        let message: UniboxMessage
        var id: DeviceDraft { draft }
    }
    /// The message a reply or forward is being prepared for (its full headers loading); other taps wait.
    @State private var openingReply: String?
    /// Mailboxes a reply may leave from, read on the first reply in this scope.
    @State private var senders = UniboxSenderDirectory()
    /// The member, workspace, sign-in and server this thread was opened under.
    @State private var actionScope: UniboxActionScope?
    @State private var fileTarget: UniboxFilingFolder?
    @State private var snoozing = false
    @State private var filing = false
    @Environment(\.uniboxThreadFiled) private var onFiled
    @Environment(\.uniboxThreadSeen) private var onSeenChanged

    /// Jumps straight into the reply composer once the thread loads
    /// (the list row's "Reply" quick action).
    let openComposerOnAppear: Bool

    init(thread: UniboxThread, openComposerOnAppear: Bool = false) {
        _store = State(initialValue: UniboxThreadStore(thread: thread))
        self.openComposerOnAppear = openComposerOnAppear
    }

    /// Opens a conversation by thread key (`thread_id`, or an unthreaded message's id); the server scopes it, unknown keys show empty.
    init(threadID: String, subject: String? = nil, mailboxID: String? = nil, openComposerOnAppear: Bool = false) {
        self.init(thread: UniboxThread(key: threadID, mailboxID: mailboxID, mailboxEmail: nil, subject: subject),
                  openComposerOnAppear: openComposerOnAppear)
    }

    private var presenceKey: String { "thread:\(store.thread.key)" }
    /// Restricted members act only through a role that acts in scope.
    private var canReply: Bool { env.session.canAct(.accessUnibox) }
    /// Reads the inbox: a draft kept on this device can still be opened while sending is paused or off.
    private var canReadInbox: Bool { env.session.can(.accessUnibox) }
    /// The CRM panel and agent drafts reach workspace-wide data a restricted member does not.
    private var unrestricted: Bool { !env.session.restricted }
    /// `GET /contacts/lookup` is gated on view contacts alone; managing contacts does not imply it.
    private var canViewContact: Bool { unrestricted && env.session.can(.viewContacts) }
    /// "Reply" to the conversation answers its newest message, so it waits until that message is loaded.
    private var canReplyNewest: Bool { canReply && store.newestMessage != nil && openingReply == nil }
    /// Generation spends workspace credit, so it follows the action gate (off while a partner pauses the workspace).
    private var canAI: Bool { env.session.canAct(.useAI) }

    var body: some View {
        withAlerts
    }

    private var threadChrome: some View {
        content
            .navigationTitle(store.subject)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(WTheme.canvas, for: .navigationBar)
            .toolbar { toolbarContent }
            .presenceResource(presenceKey, action: showComposer ? "replying" : "viewing")
            .onChange(of: showComposer) { if showComposer { composerScope = actionScope } }
            // A pause or role change while open stops the open-time mark before it is sent.
            .onChange(of: canReply) { store.marksSeen = canReply }
            // A conversation reads full height, like Mail; its actions live in the thread.
            .tabBarHidden(true)
    }

    private var withThreadLoad: some View {
        threadChrome
            .task(id: env.session.shellIdentity) {
                // A read-only member reads without marking messages seen for the workspace, like the web.
                store.marksSeen = canReply
                let scope = await UniboxActionScope.current(env)
                if scope != actionScope { resetForScope(scope) }
                guard let scope else { return }
                // A view rebuilt mid-window (a resize across the split) still offers undo, in this scope only.
                if undoSend == nil {
                    undoSend = ReplyUndoSend.pending(thread: store.thread.key, mailbox: store.thread.mailboxID, scope: scope)
                }
                async let draft: Void = loadAgentDraft()
                await store.load(env.api)
                await draft
                guard scope == actionScope else { return }
                deviceDraftRevision += 1
                if canReply, let recovered = ReplyUndoSend.takeRecovery(thread: store.thread.key, scope: scope) {
                    // A reply cancelled while another workspace was open reopens here, on the message it answered.
                    autoReplyConsumed = true
                    await openRestored(recovered)
                } else if openComposerOnAppear, !autoReplyConsumed, canReply {
                    autoReplyConsumed = true
                    if let newest = store.newestMessage {
                        await openReply(to: newest)
                    } else if store.truncated {
                        showToast("Load the newest messages to reply")
                    }
                }
            }
    }

    private var withReadState: some View {
        withThreadLoad
            .onChange(of: env.realtime.pulse(for: .unibox)) {
                Task {
                    await store.load(env.api)
                    await loadAgentDraft()
                }
            }
            .onChange(of: replyRequest) {
                if canReplyNewest, let newest = store.newestMessage {
                    Task { await openReply(to: newest) }
                } else if canReply, store.truncated {
                    showToast("Load the newest messages to reply")
                }
            }
            .onChange(of: store.seenRevision) {
                // The list beside or behind this screen follows a read change the server confirmed here.
                guard let actionScope, store.boundScope == actionScope else { return }
                onSeenChanged?(store.thread.key, store.hasUnread, actionScope)
                // The tab badge follows even with no inbox list behind (a deep link, contact history); reads coalesce.
                Task { await refreshUnreadBadge(actionScope) }
            }
            .onChange(of: undoSend?.taskID) {
                guard let actionScope else { return }
                ReplyUndoSend.remember(undoSend, thread: store.thread.key, scope: actionScope)
            }
    }

    private var withOverlay: some View {
        withReadState
            .overlay(alignment: .bottom) {
                VStack(spacing: 8) {
                    if undoSend == nil, !showComposer, canReadInbox, !shownDeviceDrafts.isEmpty {
                        deviceDraftControl
                    }
                    if let toast {
                        Text(toast)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(WTheme.inkInverse)
                            .padding(.horizontal, 16)
                            .frame(height: 38)
                            .background(WTheme.ink, in: Capsule())
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    if let undoSend {
                        UndoSendBanner(scheduledAt: undoSend.scheduledAt) {
                            await undoReplySend(undoSend)
                        } onExpired: {
                            withAnimation(.snappy) { self.undoSend = nil }
                            Task { await store.load(env.api) }
                        }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .padding(.bottom, 12)
            }
            .sensoryFeedback(.success, trigger: toastPulse)
    }

    private var withComposerSheet: some View {
        withOverlay
            .sheet(isPresented: $showComposer, onDismiss: {
                restoreSnapshot = nil
                composerAutoDraft = false
                composerAgentDraft = nil
                presentedContext = nil
                deviceDraftRevision += 1
            }) {
                if let context = presentedContext {
                    UniboxComposer(
                        context: context,
                        autoDraft: composerAutoDraft,
                        restore: restoreSnapshot,
                        agentDraft: composerAgentDraft,
                        onKeepDraft: composerAgentDraft == nil ? nil : { text in
                            // Typed under another workspace or sign-in: never shown under this one.
                            guard composerScope == actionScope, composerScope != nil else { return }
                            agentDraftText = text
                            // The composer may have dismissed the draft for a reply that then failed: keep the text.
                            agentDraftKeep = true
                            Task { await loadAgentDraft() }
                        },
                        senders: senders
                    ) { response, snapshot in
                        if composerAgentDraft != nil {
                            withAnimation(.snappy) { clearAgentDraft() }
                        }
                        agentDraftOrphan = nil
                        if let notice = snapshot.draftNotice, composerScope == actionScope { noteFollowUp(notice) }
                        Task {
                            await store.load(env.api)
                            await loadAgentDraft()
                        }
                        if let plan = snapshot.followUpPause, let scope = actionScope, plan.scope == scope {
                            // Its own task: undo is offered at once, whatever the pause requests take.
                            Task { await applyFollowUpPause(plan) }
                        }
                        switch response.sendMode {
                        case "smart", "scheduled":
                            break
                        default:
                            // Instant replies queue a short undo window server-side.
                            if let taskID = response.taskID, let scheduledAt = response.scheduledAt, let actionScope,
                               actionScope.owner == env.session.workspaceOwner {
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                    undoSend = ReplyUndoSend(taskID: taskID, scheduledAt: scheduledAt, snapshot: snapshot,
                                                             scope: actionScope,
                                                             mailboxID: snapshot.holderMailboxID ?? context.holderMailboxID ?? context.accountID)
                                }
                            }
                        }
                    }
                }
            }
    }

    private var withDraftPrompts: some View {
        withComposerSheet
            .task(id: deviceDraftLookKey) { await refreshDeviceDrafts() }
            .fullScreenCover(item: $remiePrompt) { launch in
                AssistantView(page: "unibox", initialPrompt: launch.prompt, resource: presenceKey)
            }
            .confirmationDialog("Discard this drafted reply?", isPresented: $confirmDiscardDraft, titleVisibility: .visible) {
                Button("Discard", role: .destructive) {
                    Task { await discardAgentDraft() }
                }
            } message: {
                Text("Nothing was sent. You can still write a reply yourself.")
            }
            .confirmationDialog("Send your edited reply?", isPresented: $confirmSendNewer, titleVisibility: .visible) {
                Button("Send my edited reply") { Task { await sendAgentDraft(acceptingNewer: true) } }
                if agentDraftNewer != nil {
                    Button("Use the newer version instead") { useNewerAgentDraft() }
                }
                Button("Keep reviewing", role: .cancel) {}
            } message: {
                if let newer = agentDraftNewer, let agentDraft {
                    Text("A newer version of the draft arrived while you edited. \(newer.changes(since: agentDraft)) Your text goes out to \(newer.toAddr) with the subject \"\(newer.subject)\".")
                }
            }
            .confirmationDialog("Send this reply again?", isPresented: $confirmApproveAgain, titleVisibility: .visible) {
                Button("Send as a new reply") {
                    approver.sendAgainAnyway()
                    Task { await sendAgentDraft(acceptingNewer: approveAgainAcceptingNewer) }
                }
                Button("Don't send", role: .cancel) {}
            } message: {
                Text(approver.attempt.outcomeUnknown
                     ? "Warmbly couldn't confirm whether the last attempt went out. Check the thread first: if it did, the recipient gets this twice."
                     : "The last attempt may already have gone out, and what you're sending changed since. Sending now is a new reply: if the first went out, the recipient gets both.")
            }
    }

    private var withFilingPrompts: some View {
        withDraftPrompts
            .confirmationDialog(
                fileTarget.map { "\($0.verb)?" } ?? "",
                isPresented: Binding(get: { fileTarget != nil }, set: { if !$0 { fileTarget = nil } }),
                titleVisibility: .visible,
                presenting: fileTarget
            ) { folder in
                Button(folder.verb, role: folder == .trash ? .destructive : nil) {
                    Task { await file(folder) }
                }
            } message: { folder in
                Text(UniboxFilingCopy.explain(folder, count: 1))
            }
            .sheet(isPresented: $showLabelEditor) {
                UniboxLabelPicker(mode: .thread(store))
            }
            .sheet(isPresented: $showContactPanel) {
                UniboxContactPanel(
                    email: store.contactAddress ?? "",
                    threadID: store.thread.key,
                    mailboxID: store.thread.mailboxID,
                    mailboxEmail: store.thread.mailboxEmail,
                    senderHeader: store.contactAddress.flatMap { address in
                        store.messages.first { $0.senderBare.lowercased() == address.lowercased() }?.sender
                    },
                    wroteBack: store.counterpartyWrote,
                    scope: actionScope
                )
                    // The panel is its own sheet; leaving it must not close the thread behind it.
                    .environment(\.closeDetail, nil)
            }
    }

    private var withAlerts: some View {
        withFilingPrompts
            .sensoryFeedback(.impact(weight: .light), trigger: snoozed)
            .confirmationDialog(
                "Cancel scheduled send?",
                isPresented: Binding(
                    get: { cancelTarget != nil },
                    set: { if !$0 { cancelTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: cancelTarget
            ) { item in
                Button("Cancel send", role: .destructive) {
                    Task { await cancelScheduled(item) }
                }
            } message: { _ in
                Text("This send won't go out.")
            }
            .alert("Follow-ups", isPresented: Binding(
                get: { followUpNotice != nil && !showComposer },
                set: { if !$0 { followUpNotice = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(followUpNotice ?? "")
            }
            .alert("Something went wrong", isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(actionError ?? "")
            }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // The subject lives in the content header; the bar carries a quiet count.
        ToolbarItem(placement: .principal) {
            if store.hasLoaded, !store.messages.isEmpty {
                Text("\(store.messages.count) message\(store.messages.count == 1 ? "" : "s")")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
                    .contentTransition(.numericText())
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            ResourceViewers(resource: presenceKey)
            if canReply, canAI, agentDraft == nil, store.hasLoaded, !store.messages.isEmpty {
                Button {
                    if let newest = store.newestMessage { Task { await openReply(to: newest, drafting: true) } }
                } label: {
                    Image(systemName: "sparkles")
                }
                .disabled(!canReplyNewest)
                .accessibilityLabel("Draft a reply with AI")
            }
            if canReply, store.hasLoaded, !store.messages.isEmpty {
                Button {
                    if let newest = store.newestMessage { Task { await openReply(to: newest) } }
                } label: {
                    Image(systemName: "arrowshape.turn.up.left")
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!canReplyNewest)
                .accessibilityLabel("Reply")
                .accessibilityHint(store.truncated ? "Load the rest of the conversation to reply to its newest message" : "Replies to the newest message")
            }
            Menu {
                if canReply, let newest = store.newestMessage {
                    Button {
                        Task { await openForward(newest) }
                    } label: {
                        Label("Forward", systemImage: "arrowshape.turn.up.right")
                    }
                    .disabled(openingReply != nil)
                }
                if canViewContact, store.contactAddress != nil {
                    Button {
                        showContactPanel = true
                    } label: {
                        Label("View contact", systemImage: "person.crop.circle")
                    }
                }
                if canReply {
                    Section {
                        Button {
                            fileTarget = .archive
                        } label: {
                            Label(UniboxFilingFolder.archive.verb, systemImage: UniboxFilingFolder.archive.symbol)
                        }
                        .keyboardShortcut("a", modifiers: [.control, .command])
                        Button {
                            fileTarget = .inbox
                        } label: {
                            Label(UniboxFilingFolder.inbox.verb, systemImage: UniboxFilingFolder.inbox.symbol)
                        }
                        Button(role: .destructive) {
                            fileTarget = .trash
                        } label: {
                            Label(UniboxFilingFolder.trash.verb, systemImage: UniboxFilingFolder.trash.symbol)
                        }
                        .keyboardShortcut(.delete, modifiers: .command)
                    }
                    .disabled(filing)
                    Button {
                        showLabelEditor = true
                    } label: {
                        Label("Edit labels", systemImage: "tag")
                    }
                    Menu {
                        ForEach(Array(UniboxSnoozePreset.allCases.enumerated()), id: \.offset) { _, preset in
                            Button(preset.label) {
                                Task { await snooze(until: preset.date) }
                            }
                        }
                    } label: {
                        Label(store.snoozedUntil == nil ? "Snooze" : "Snooze until another time", systemImage: "moon.zzz")
                    }
                    .disabled(snoozing)
                    if store.snoozedUntil != nil {
                        Button {
                            Task { await unsnooze() }
                        } label: {
                            Label("Unsnooze", systemImage: "bell")
                        }
                        .disabled(snoozing)
                    }
                }
                if canAI {
                    Button {
                        remiePrompt = AssistantLaunch(prompt: remieSummaryPrompt)
                    } label: {
                        Label("Summarize with Remie", systemImage: "sparkle")
                    }
                }
                Button {
                    Task { await store.load(env.api) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if store.isLoading, !store.hasLoaded {
            ScrollView { SkeletonRows(rows: 4) }
        } else if let error = store.errorMessage, store.messages.isEmpty {
            ErrorStateView(title: "Couldn't load conversation", message: error) {
                await store.load(env.api)
            }
        } else if store.messages.isEmpty {
            EmptyStateView(title: "No messages", message: "This conversation is empty.")
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        subjectHeader
                        if !store.labels.isEmpty || canReply { labelStrip }
                        Hairline()
                        ForEach(Array(store.messages.enumerated()), id: \.element.id) { index, message in
                            UniboxMessageRow(
                                message: message,
                                store: store,
                                isFirst: index == 0,
                                isLast: index == store.messages.count - 1,
                                repliedTo: store.repliedToMessage(before: index),
                                onReply: canReply ? {
                                    Task { await openReply(to: message) }
                                } : nil,
                                // The AI drafts from the whole conversation, so it answers the newest message only.
                                onAIReply: canReply && canAI && agentDraft == nil && store.newestMessage?.id == message.id ? {
                                    Task { await openReply(to: message, drafting: true) }
                                } : nil,
                                onForward: canReply ? {
                                    Task { await openForward(message) }
                                } : nil,
                                opening: openingReply == message.id,
                                actionsBusy: openingReply != nil,
                                canMarkSeen: canReply,
                                onSeenFailed: { message in actionError = message },
                                onJump: { id in
                                    withAnimation(.snappy) { proxy.scrollTo(id, anchor: .top) }
                                }
                            )
                            .id(message.id)
                        }
                        if let agentDraft, canReply, unrestricted {
                            AgentDraftCard(
                                draft: agentDraft,
                                text: agentDraftText,
                                busy: agentDraftBusy || approver.isSending,
                                newer: agentDraftNewer,
                                onSend: { Task { await sendAgentDraft() } },
                                onEdit: { editAgentDraft(agentDraft) },
                                onRevert: { withAnimation(.snappy) { agentDraftText = agentDraft.body } },
                                onDiscard: { confirmDiscardDraft = true },
                                onUseNewer: { useNewerAgentDraft() }
                            )
                            .padding(.horizontal, 16)
                            .padding(.top, 6)
                            .padding(.bottom, 14)
                            .id("agent-draft")
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                        if let orphan = agentDraftOrphan, canReply {
                            orphanStrip(orphan)
                                .padding(.horizontal, 16)
                                .padding(.bottom, 14)
                                .transition(.opacity)
                        }
                        if store.truncated || store.loadMoreError != nil { continueStrip }
                        if !store.scheduled.isEmpty { scheduledStrip }
                        Color.clear.frame(height: 1).id("thread-end")
                    }
                    .animation(.spring(response: 0.4, dampingFraction: 0.86), value: agentDraft?.id)
                    .padding(.vertical, 4)
                }
                .background(WTheme.canvas)
                .refreshable { await store.load(env.api) }
                // This view only exists once loaded, so land here rather than on a load change.
                .task {
                    // Land on the newest message like a mail client.
                    if store.messages.count > 1, let last = store.messages.last?.id {
                        await Task.yield()
                        proxy.scrollTo(last, anchor: .top)
                    }
                    #if DEBUG
                    if ProcessInfo.processInfo.environment["WARMBLY_DEBUG_THREAD"] == "end" {
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            proxy.scrollTo("thread-end", anchor: .bottom)
                        }
                    }
                    if ProcessInfo.processInfo.environment["WARMBLY_DEBUG_THREAD"] == "edit" {
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            if let agentDraft { editAgentDraft(agentDraft) }
                        }
                    }
                    #endif
                }
            }
        }
    }

    // MARK: Header

    private var subjectHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let mailbox = store.thread.mailboxEmail ?? store.replyAccountEmail {
                Text(mailbox)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
                    .lineLimit(1)
            }
            Text(store.subject.isEmpty ? "(no subject)" : store.subject)
                .displayFont(24)
                .foregroundStyle(WTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let until = store.snoozedUntil {
                Label("Snoozed for you until \(until.formatted(date: .abbreviated, time: .shortened))", systemImage: "moon.zzz")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WTheme.inkSecondary)
                    .transition(.opacity)
            }
            if store.truncated {
                Text("Showing the first \(store.messages.count.formatted()) messages, oldest first. Newer ones load from Continue loading at the end; Reply to the conversation waits until they have.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }

    // MARK: Labels

    private var labelStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.labels) { label in
                    LabelChip(label: label)
                }
                if canReply {
                    Button {
                        showLabelEditor = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: store.labels.isEmpty ? "tag" : "plus")
                                .font(.system(size: 10, weight: .medium))
                            if store.labels.isEmpty {
                                Text("Add label")
                                    .font(.system(size: 12, weight: .medium))
                            }
                        }
                        .foregroundStyle(WTheme.inkSecondary)
                        .padding(.horizontal, store.labels.isEmpty ? 10 : 0)
                        .frame(minWidth: 26, minHeight: 26)
                        .background(WTheme.raised, in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                                .foregroundStyle(WTheme.hairlineStrong)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit labels")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .padding(.bottom, 14)
    }

    // MARK: Scheduled inline

    private var scheduledStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            Hairline()
            Text("Scheduled")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WTheme.inkTertiary)
                .padding(.horizontal, 16)
                .padding(.top, 8)
            ForEach(store.scheduled) { item in
                ScheduledRow(item: item, showThread: false, canCancel: canReply) {
                    cancelTarget = item
                }
                .padding(.horizontal, 16)
            }
        }
        .padding(.bottom, 12)
    }

    // MARK: Continue loading

    /// Foot of a partly read conversation: what's shown and a manual "Continue loading"; a failure keeps what's shown.
    private var continueStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            Hairline()
            Text(store.truncated
                 ? "\(store.messages.count.formatted()) messages shown. This conversation has newer ones."
                 : "\(store.messages.count.formatted()) messages shown.")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(WTheme.ink)
            if let error = store.loadMoreError {
                Text(error)
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.negative)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if store.truncated {
                Button {
                    Task { await store.loadMore(env.api) }
                } label: {
                    HStack(spacing: 8) {
                        if store.isLoadingMore { ProgressView().controlSize(.small) }
                        Text(store.isLoadingMore ? "Loading newer messages" : store.loadMoreError != nil ? "Try again" : "Continue loading")
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(OutlineButtonStyle(size: .small))
                .disabled(store.isLoadingMore || store.isLoading)
                .accessibilityHint("Loads the next 500 messages below this one")
            } else {
                Button("Refresh conversation") { Task { await store.load(env.api) } }
                    .buttonStyle(OutlineButtonStyle(size: .small))
                    .frame(minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
        .id("thread-continue")
    }

    // MARK: Opening the composer

    /// Opens a reply after loading only that message's headers, addressed exactly from it; a failed load opens nothing and says so.
    private func openReply(to message: UniboxMessage, drafting: Bool = false,
                           restore: UniboxReplySnapshot? = nil, seedBody: String? = nil, savedDraft: Bool = false) async {
        guard savedDraft ? canReadInbox : canReply, openingReply == nil, let scope = actionScope, store.boundScope == scope else { return }
        openingReply = message.id
        defer { if scope == actionScope { openingReply = nil } }
        await senders.ensureLoaded(env.api, scope: scope, canReadDirectory: env.session.can(.viewCampaigns))
        let detail: UniboxMessageDetail
        do {
            detail = try await store.requireBody(env.api, messageID: message.id)
        } catch is CancellationError {
            return
        } catch {
            guard scope == actionScope else { return }
            actionError = "Couldn't load the message you chose, so the reply wasn't opened. Tap Reply to try again. \(error.localizedDescription)"
            return
        }
        guard scope == actionScope, await scope.isCurrent(env) else { return }
        // The holder and the mailbox that emailed them are read exactly, wherever they sit in the directory.
        let holder = [detail.emailID, message.emailID, store.thread.mailboxID].compactMap { $0 }.first { !$0.isEmpty }
        let answers = message.answersMailboxID.flatMap { $0.isEmpty || $0 == holder ? nil : $0 }
        let lookups = await senders.resolve(env.api, ids: [holder, answers, restore?.senderMailboxID])
        guard scope == actionScope, await scope.isCurrent(env) else { return }
        let isNewest = store.newestMessage?.id == message.id
        guard var context = UniboxReplyPlanner.reply(to: message, detail: detail, isNewest: isNewest, thread: store.thread,
                                                     fallbackSubject: store.subject, senders: senders) else {
            actionError = "Couldn't tell which mailbox holds this message, so the reply wasn't opened."
            return
        }
        if let answers, lookups[answers] == .failed, context.senderReason == .holder {
            // Never moved silently: the member hears that the usual sender could not be checked.
            context.notes.append("Couldn't check the mailbox that first emailed them, so this starts from the mailbox holding the conversation. Open From to check before sending.")
        }
        if let restore { context.chosenSenderID = restore.senderMailboxID }
        var restored = restore
        if restored == nil, let seedBody {
            restored = UniboxReplySnapshot(to: context.to, cc: [], bcc: [], subject: context.subject, body: seedBody)
        }
        present(context, restore: restored, drafting: drafting && isNewest)
    }

    /// Forwards one stored message from the mailbox holding it; the server attaches it, so only its id travels.
    private func openForward(_ message: UniboxMessage, restore: UniboxReplySnapshot? = nil, savedDraft: Bool = false) async {
        guard savedDraft ? canReadInbox : canReply, openingReply == nil, let scope = actionScope, store.boundScope == scope else { return }
        openingReply = message.id
        defer { if scope == actionScope { openingReply = nil } }
        await senders.ensureLoaded(env.api, scope: scope, canReadDirectory: env.session.can(.viewCampaigns))
        // The preview is enough to forward; its headers only name the source more fully when they load.
        let detail = try? await store.requireBody(env.api, messageID: message.id)
        guard scope == actionScope, await scope.isCurrent(env) else { return }
        let holder = [detail?.emailID, message.emailID, store.thread.mailboxID].compactMap { $0 }.first { !$0.isEmpty }
        await senders.resolve(env.api, ids: [holder, restore?.senderMailboxID])
        guard scope == actionScope, await scope.isCurrent(env) else { return }
        guard var context = UniboxReplyPlanner.forward(message, detail: detail, isNewest: store.newestMessage?.id == message.id,
                                                       thread: store.thread, fallbackSubject: store.subject, senders: senders) else {
            actionError = "Couldn't tell which mailbox holds this message, so the forward wasn't opened."
            return
        }
        if let restore { context.chosenSenderID = restore.senderMailboxID }
        present(context, restore: restore, drafting: false)
    }

    /// Reopens an undone reply or forward on the message it answered, never on whatever is newest now.
    private func openRestored(_ snapshot: UniboxReplySnapshot) async {
        if let id = snapshot.sourceMessageID, let message = store.messages.first(where: { $0.id == id }) {
            if snapshot.forward != nil {
                await openForward(message, restore: snapshot)
            } else {
                await openReply(to: message, restore: snapshot)
            }
            return
        }
        guard canReply, let scope = actionScope else { return }
        await senders.ensureLoaded(env.api, scope: scope, canReadDirectory: env.session.can(.viewCampaigns))
        await senders.resolve(env.api, ids: [snapshot.senderMailboxID, snapshot.holderMailboxID])
        guard scope == actionScope, await scope.isCurrent(env) else { return }
        guard let context = UniboxReplyPlanner.restored(snapshot, thread: store.thread, senders: senders) else {
            actionError = "The reply you undid couldn't be reopened here. Its text: \(snapshot.body)"
            return
        }
        present(context, restore: snapshot, drafting: false)
    }

    private func present(_ context: UniboxComposeContext, restore: UniboxReplySnapshot?, drafting: Bool, agentDraft: AgentThreadDraft? = nil) {
        presentedContext = context
        restoreSnapshot = restore
        composerAgentDraft = agentDraft
        composerAutoDraft = drafting
        showComposer = true
    }

    /// Agent draft context: reviewed mailbox and recipient, linked to the newest message when loaded, otherwise by the server.
    private func agentContext(_ target: AgentThreadDraft) -> UniboxComposeContext? {
        let newest = store.newestMessage
        let holder = newest?.emailID ?? store.messages.last?.emailID ?? store.thread.mailboxID
        guard let sender = target.emailAccountID ?? holder else { return nil }
        let header = newest.flatMap { store.bodies[$0.id]?.messageID }.flatMap { $0.isEmpty ? nil : $0 }
        return UniboxComposeContext(
            accountID: sender,
            accountEmail: senders.address(of: sender) ?? (sender == store.thread.mailboxID ? store.thread.mailboxEmail : nil),
            to: [target.toAddr],
            cc: [],
            subject: target.subject,
            threadID: store.thread.key,
            inReplyTo: header.map { [$0] } ?? [],
            sourceMessageID: newest?.id,
            holderMailboxID: holder,
            senderReason: .agentDraft,
            chosenSenderID: target.emailAccountID,
            senderLocked: true
        )
    }

    /// Opens the full composer on the draft, with every AI tool, instead of editing in the card.
    /// The composer shows the recipient and subject in full, so a newer version is adopted there.
    private func editAgentDraft(_ draft: AgentThreadDraft) {
        // The composer approves with its own key, so it would be a new send of a reply that may have gone out.
        guard !approver.attempt.mayHaveSent else {
            actionError = "The last send of this reply may already have gone out. Tap Send on the card to check how it ended before editing."
            return
        }
        let target = agentDraftNewer ?? draft
        if agentDraftNewer != nil {
            agentDraft = target
            agentDraftNewer = nil
        }
        guard let context = agentContext(target) else {
            actionError = "Couldn't tell which mailbox this drafted reply goes out from."
            return
        }
        let restore = UniboxReplySnapshot(to: [target.toAddr], cc: [], bcc: [], subject: target.subject, body: agentDraftText,
                                          sourceMessageID: context.sourceMessageID, senderMailboxID: context.accountID,
                                          holderMailboxID: context.holderMailboxID)
        present(context, restore: restore, drafting: false, agentDraft: target)
    }

    /// Edits whose draft was sent or dismissed elsewhere: they can still go out as an ordinary reply.
    private func orphanStrip(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("The drafted reply you edited was sent or dismissed elsewhere. Your edits are still here.",
                  systemImage: "exclamationmark.bubble")
                .font(.system(size: 13))
                .foregroundStyle(WTheme.ink)
            HStack(spacing: 8) {
                if let newest = store.newestMessage {
                    Button("Reply with my edits") {
                        Task {
                            await openReply(to: newest, seedBody: text)
                            if showComposer { agentDraftOrphan = nil }
                        }
                    }
                    .buttonStyle(OutlineButtonStyle(size: .small))
                    .disabled(!canReplyNewest)
                }
                Button("Copy") { UIPasteboard.general.string = text }
                    .buttonStyle(OutlineButtonStyle(size: .small))
                Spacer(minLength: 0)
                Button("Dismiss") { withAnimation(.snappy) { agentDraftOrphan = nil } }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(WTheme.inkSecondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
    }

    /// Sent to Remie as the first message; the agent reads the thread itself.
    private var remieSummaryPrompt: String {
        let who = store.counterpartyAddress.map { " with \($0)" } ?? ""
        let subject = store.subject.isEmpty ? "" : " (subject \"\(store.subject)\")"
        return "Summarize my email conversation\(who)\(subject), thread \(store.thread.key). Tell me where it stands and what I should do next."
    }

    private struct DataList<T: Decodable & Sendable>: Decodable, Sendable { var data: [T] }

    /// Whether the card's text differs from the version the member reviewed.
    private var agentDraftEdited: Bool {
        agentDraft.map { agentDraftText != $0.body } ?? false
    }

    /// Loads the pending agent draft; the card follows an untouched draft an API writer replaced and keeps the member's edits otherwise.
    private func loadAgentDraft() async {
        guard canReply, unrestricted, let scope = actionScope else { return }
        guard let list: DataList<AgentThreadDraft> = try? await scope.run({ try await env.api.get("unibox/agent-drafts") }),
              scope == actionScope, await scope.isCurrent(env), !agentDraftBusy, !approver.isSending,
              // While an approval may have gone out the card stays, so the unchanged retry can ask for its answer.
              !(approver.attempt.mayHaveSent && agentDraft != nil && approverDraftID == agentDraft?.id) else { return }
        let match = list.data.first { $0.threadID == store.thread.key && $0.status == "pending" }
        // The list is capped, so a draft missing from a full page may still be pending.
        if match == nil, list.data.count >= 100, agentDraft != nil { return }
        applyServerDraft(match)
    }

    private func applyServerDraft(_ match: AgentThreadDraft?) {
        let edited = agentDraftEdited
        withAnimation(.snappy) {
            switch (agentDraft, match) {
            case (nil, nil):
                agentDraftNewer = nil
            case let (nil, match?):
                agentDraft = match
                agentDraftText = match.body
                agentDraftNewer = nil
            case (_?, nil):
                let text = agentDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
                if edited || agentDraftKeep, !text.isEmpty { agentDraftOrphan = agentDraftText }
                clearAgentDraft()
            case let (current?, match?):
                if !match.differs(from: current) {
                    agentDraftNewer = nil
                } else if edited {
                    agentDraftNewer = match
                } else {
                    agentDraft = match
                    agentDraftText = match.body
                    agentDraftNewer = nil
                }
            }
        }
    }

    private func clearAgentDraft() {
        agentDraft = nil
        agentDraftNewer = nil
        agentDraftText = ""
        agentDraftKeep = false
    }

    /// Drops the member's edits for the newer version the server holds.
    private func useNewerAgentDraft() {
        guard let newer = agentDraftNewer else { return }
        withAnimation(.snappy) {
            agentDraft = newer
            agentDraftText = newer.body
            agentDraftNewer = nil
        }
    }

    /// One approver per draft id: its idempotency key covers retries of that draft and nothing else.
    private func approver(for draftID: String) -> UniboxComposerStore {
        if approverDraftID != draftID {
            approver = UniboxComposerStore()
            approverDraftID = draftID
        }
        return approver
    }

    /// Approves exactly the card's text, only after the server confirms the reviewed version, so a replaced body is never sent unread.
    private func sendAgentDraft(acceptingNewer: Bool = false) async {
        guard let reviewed = agentDraft, !agentDraftBusy, !approver.isSending else { return }
        let text = agentDraftText
        if let problem = AgentDraftApproval.problem(text) {
            actionError = problem
            return
        }
        if agentDraftNewer != nil, !acceptingNewer {
            confirmSendNewer = true
            return
        }
        // Choosing to send against the newer version makes it the one reviewed.
        let target = acceptingNewer ? (agentDraftNewer ?? reviewed) : reviewed
        // Only the same draft and text retry under the earlier key; anything else is a new send the member must choose.
        let retrying = approverDraftID == target.id && approver.attempt.mayHaveSent
        if approver.attempt.mayHaveSent,
           approverDraftID != target.id || approver.needsConfirmation(draftID: target.id, request: AgentDraftApproval.request(target, text: text)) {
            approveAgainAcceptingNewer = acceptingNewer
            confirmApproveAgain = true
            return
        }
        guard let scope = actionScope, await scope.isCurrent(env) else {
            actionError = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        agentDraftBusy = true
        defer { agentDraftBusy = false }
        do {
            // A same-key retry asks for the first answer; the draft reading as gone could be that attempt itself.
            let check: AgentDraftApproval.Check = retrying
                ? .same : try await scope.run { try await AgentDraftApproval.check(env.api, reviewed: target) }
            guard scope == actionScope, text == agentDraftText else { return }
            switch check {
            case .same, .unverified:
                break
            case let .changed(current), let .replaced(current):
                showChangedAgentDraft(current, reviewed: target, text: text)
                return
            case .gone:
                if text != reviewed.body { agentDraftOrphan = text }
                withAnimation(.snappy) { clearAgentDraft() }
                showToast("This draft was already sent or dismissed")
                return
            }
            // Captured before the send, so an undo reopens on the message answered, not the reply that follows it.
            let anchor = agentContext(target)
            let claimer = approver(for: target.id)
            let approved = AgentDraftApproval.request(target, text: text)
            let response = try await scope.run {
                try await claimer.approve(env.api, draftID: target.id, request: approved)
            }
            guard await scope.isCurrent(env), scope == actionScope else { return }
            withAnimation(.snappy) { clearAgentDraft() }
            agentDraftOrphan = nil
            await store.load(env.api)
            let snapshot = UniboxReplySnapshot(to: [target.toAddr], cc: [], bcc: [], subject: target.subject, body: approved.body ?? text,
                                               sourceMessageID: anchor?.sourceMessageID,
                                               senderMailboxID: target.emailAccountID ?? anchor?.accountID,
                                               holderMailboxID: anchor?.holderMailboxID, inReplyTo: anchor?.inReplyTo,
                                               quote: UniboxQuoteChoice(parents: []))
            if response.sendMode == "instant" || response.sendMode == nil,
               let taskID = response.taskID, let scheduledAt = response.scheduledAt {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    undoSend = ReplyUndoSend(taskID: taskID, scheduledAt: scheduledAt, snapshot: snapshot,
                                             scope: scope, mailboxID: anchor?.holderMailboxID ?? target.emailAccountID ?? store.replyAccountID)
                }
            } else {
                showToast("Reply queued")
            }
        } catch UniboxSendError.alreadySending {
            return
        } catch UniboxSendError.draftChanged {
            // The claim refused a newer version under the same id: show it beside the member's text, which is kept.
            let check = try? await scope.run { try await AgentDraftApproval.check(env.api, reviewed: target) }
            guard scope == actionScope else { return }
            switch check {
            case let .changed(current)?, let .replaced(current)?:
                showChangedAgentDraft(current, reviewed: target, text: text)
            default:
                actionError = UniboxSendError.draftChanged.localizedDescription
            }
        } catch UniboxSendError.alreadyHandled {
            if text != reviewed.body { agentDraftOrphan = text }
            withAnimation(.snappy) { clearAgentDraft() }
            showToast("This draft was already handled")
            agentDraftBusy = false
            await loadAgentDraft()
        } catch {
            actionError = error.localizedDescription
            // A refused claim (re-pointed or removed draft) shows the thread's current draft; an uncertain one keeps the card.
            agentDraftBusy = false
            if !approver.attempt.mayHaveSent { await loadAgentDraft() }
        }
    }

    /// A newer draft than reviewed: unedited text follows it, edited text stays beside it, and nothing sends until the member does.
    private func showChangedAgentDraft(_ current: AgentThreadDraft, reviewed target: AgentThreadDraft, text: String) {
        if text != target.body {
            agentDraft = target
            agentDraftText = text
            agentDraftNewer = current
        } else {
            agentDraft = current
            agentDraftText = current.body
            agentDraftNewer = nil
        }
        actionError = "The drafted reply changed just before sending, so nothing was sent. \(current.changes(since: target)) Review it and send again."
    }

    private func discardAgentDraft() async {
        guard let draft = agentDraft, !agentDraftBusy, !approver.isSending else { return }
        guard let scope = actionScope, await scope.isCurrent(env) else {
            actionError = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        agentDraftBusy = true
        defer { agentDraftBusy = false }
        do {
            let _: WorkspaceValue = try await scope.run { try await env.api.request(.post, "unibox/agent-drafts/\(draft.id)/discard") }
            guard scope == actionScope else { return }
            withAnimation(.snappy) { clearAgentDraft() }
            // Discarded while pending, so no earlier approval of it claimed and sent it.
            if approverDraftID == draft.id {
                approver = UniboxComposerStore()
                approverDraftID = nil
            }
            showToast("Draft discarded")
        } catch APIError.server(let status, _) where status == 404 {
            guard scope == actionScope else { return }
            let mine = approverDraftID == draft.id && approver.attempt.mayHaveSent
            withAnimation(.snappy) { clearAgentDraft() }
            showToast(mine ? "Already handled. Your earlier send may have gone out: check the thread" : "This draft was already handled")
        } catch {
            actionError = error.localizedDescription
        }
        await loadAgentDraft()
    }

    /// Forgets everything bound to the previous member, workspace or sign-in.
    private func resetForScope(_ scope: UniboxActionScope?) {
        actionScope = scope
        // Messages, read state, labels and snooze read under the last scope are never shown under this one.
        store.bind(scope)
        showContactPanel = false
        showLabelEditor = false
        snoozing = false
        undoSend = nil
        clearAgentDraft()
        agentDraftOrphan = nil
        approver = UniboxComposerStore()
        approverDraftID = nil
        restoreSnapshot = nil
        fileTarget = nil
        presentedContext = nil
        openingReply = nil
        deviceDrafts = []
        deviceDraftProbe += 1
        followUpNotice = nil
        if showComposer { showComposer = false }
    }

    /// Changes when the loaded messages, the scope or a closed composer may change which drafts exist.
    private var deviceDraftLookKey: String {
        [actionScope.map { "\($0.identity)|\($0.owner.userID)|\($0.owner.orgID)" } ?? "",
         String(store.messages.count), store.messages.first?.id ?? "", store.messages.last?.id ?? "",
         String(deviceDraftRevision), canReadInbox ? "1" : "0"].joined(separator: "|")
    }

    /// Device drafts for the loaded messages under this member and workspace, matched by digest off the main actor; none opened unasked.
    private func refreshDeviceDrafts() async {
        deviceDraftProbe += 1
        let probe = deviceDraftProbe
        guard canReadInbox, let scope = actionScope, let owner = env.session.workspaceOwner, scope.owner == owner,
              store.boundScope == scope else {
            deviceDrafts = []
            return
        }
        var keys: [UniboxReplyDraftKey] = []
        for message in store.messages {
            guard let holder = message.emailID ?? store.thread.mailboxID, !holder.isEmpty else { continue }
            for kind in [UniboxReplyDraftKey.Kind.reply, .forward] {
                keys.append(UniboxReplyDraftKey(kind: kind, threadID: store.thread.key, sourceMessageID: message.id, holderMailboxID: holder))
            }
        }
        let filed = await UniboxReplyDrafts.filed(keys, owner: owner)
        guard probe == deviceDraftProbe, scope == actionScope, owner == env.session.workspaceOwner, store.boundScope == scope else { return }
        deviceDrafts = keys.filter(filed.contains).reversed().map { DeviceDraft(messageID: $0.sourceMessageID, kind: $0.kind) }
    }

    /// Device drafts whose message is still loaded here.
    private var shownDeviceDrafts: [DeviceDraftRow] {
        deviceDrafts.compactMap { draft in
            store.messages.first { $0.id == draft.messageID }.map { DeviceDraftRow(draft: draft, message: $0) }
        }
    }

    private func openDeviceDraft(_ draft: DeviceDraft, _ message: UniboxMessage) {
        Task {
            if draft.kind == .forward {
                await openForward(message, savedDraft: true)
            } else {
                await openReply(to: message, savedDraft: true)
            }
        }
    }

    private func deviceDraftTitle(_ draft: DeviceDraft, _ message: UniboxMessage) -> String {
        let who = message.sender.isEmpty ? "a message" : UniboxAddress.display(message.sender)
        return "\(draft.kind == .forward ? "Forward of" : "Reply to") \(who) · \(UniboxFormat.absoluteTime(message.internalDate))"
    }

    /// One saved draft opens directly; several are listed so each can be reached.
    @ViewBuilder
    private var deviceDraftControl: some View {
        let drafts = shownDeviceDrafts
        let label = drafts.count == 1
            ? (drafts[0].draft.kind == .forward ? "Forward draft saved on this device" : "Reply draft saved on this device")
            : "\(drafts.count) drafts saved on this device"
        let capsule = Label(label, systemImage: "lock.doc")
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(WTheme.ink)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(WTheme.fill, in: Capsule())
        Group {
            if drafts.count == 1 {
                Button { openDeviceDraft(drafts[0].draft, drafts[0].message) } label: { capsule }
            } else {
                Menu {
                    ForEach(drafts) { row in
                        Button(deviceDraftTitle(row.draft, row.message)) { openDeviceDraft(row.draft, row.message) }
                    }
                } label: { capsule }
            }
        }
        .buttonStyle(.plain)
        .disabled(openingReply != nil)
        .accessibilityHint(canReply
            ? "Opens the message it belongs to, where you can restore it"
            : "Opens the draft to read or edit; sending is off for this workspace right now")
    }

    // MARK: Actions

    /// Asks for the tab badge count again while the scope the read change happened in is still open.
    private func refreshUnreadBadge(_ scope: UniboxActionScope) async {
        guard await scope.isCurrent(env) else { return }
        env.badges.refreshUnibox()
    }

    /// Back to the list: pops the stack, or empties the detail column beside it.
    private func leave() {
        if let closeDetail { closeDetail() } else { dismiss() }
    }

    private func snooze(until: Date) async {
        guard !snoozing else { return }
        guard let scope = actionScope, await scope.isCurrent(env), store.boundScope == scope else {
            actionError = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        snoozing = true
        defer { snoozing = false }
        do {
            try await store.snooze(env.api, until: until)
            guard scope == actionScope else { return }
            snoozed.toggle()
            leave()
        } catch {
            guard scope == actionScope else { return }
            actionError = error.localizedDescription
        }
    }

    /// Wakes the member's own snooze of this conversation now, as the dashboard's Un-snooze does.
    private func unsnooze() async {
        guard !snoozing else { return }
        guard let scope = actionScope, await scope.isCurrent(env), store.boundScope == scope else {
            actionError = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        snoozing = true
        defer { snoozing = false }
        do {
            try await store.unsnooze(env.api)
            guard scope == actionScope else { return }
            showToast("Back in your inbox")
        } catch {
            guard scope == actionScope else { return }
            actionError = "Couldn't unsnooze. \(error.localizedDescription)"
            await store.loadSnooze(env.api)
        }
    }

    private func cancelScheduled(_ item: ScheduledSend) async {
        guard let scope = actionScope, await scope.isCurrent(env) else {
            actionError = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        do {
            try await store.cancelScheduled(env.api, taskID: item.taskID)
            showToast("Scheduled send cancelled")
        } catch let gone as UniboxScheduledGone {
            actionError = gone.localizedDescription
            await store.load(env.api)
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// Files the conversation, then leaves it; the list offers Undo where it knows the folder it came from.
    private func file(_ folder: UniboxFilingFolder) async {
        guard !filing else { return }
        guard let scope = actionScope, await scope.isCurrent(env) else {
            actionError = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        filing = true
        defer { filing = false }
        do {
            try await store.file(env.api, folder: folder)
            guard scope == actionScope else { return }
            if let onFiled {
                // The list decides what the detail column shows next; a pushed screen pops itself.
                onFiled(store.thread.key, folder)
                if closeDetail == nil { dismiss() }
            } else {
                leave()
            }
        } catch {
            actionError = "Couldn't \(folder.verb.lowercased()). \(error.localizedDescription)"
        }
    }

    /// Cancels the queued reply and restores the composer in the workspace it was sent from; 404 means it already went.
    private func undoReplySend(_ undo: ReplyUndoSend) async {
        guard await undo.scope.isCurrent(env) else {
            withAnimation(.snappy) { undoSend = nil }
            showToast("That reply belongs to another workspace, so it can't be undone here.")
            return
        }
        do {
            let _: EmptyBody = try await undo.scope.run { try await env.api.delete("unibox/scheduled/\(undo.taskID)") }
            ReplyUndoSend.remember(nil, thread: store.thread.key, scope: undo.scope)
            // Cancelled, but the screen moved on: keep the reply to reopen where it was written.
            guard await undo.scope.isCurrent(env), undo.scope == actionScope else {
                ReplyUndoSend.keepRecovery(undo.snapshot, thread: store.thread.key, scope: undo.scope)
                return
            }
            withAnimation(.snappy) { undoSend = nil }
            if undo.snapshot.followUpPause != nil {
                noteFollowUp("Cancelling the reply doesn't undo its follow-up pause. A campaign it paused stays paused until you resume it from the contact's campaign activity.")
            }
            // Reopens on the message the reply answered and the mailbox it went from, not on anything newer.
            await openRestored(undo.snapshot)
            if !showComposer, actionError == nil {
                // Cancelled but not reopened (another reply was opening): the text is not lost.
                actionError = "The reply was cancelled, but couldn't reopen. Its text: \(undo.snapshot.body)"
            }
        } catch APIError.server(let status, _) where status == 404 {
            ReplyUndoSend.remember(nil, thread: store.thread.key, scope: undo.scope)
            guard undo.scope == actionScope else { return }
            withAnimation(.snappy) { undoSend = nil }
            showToast("Already sent")
            Task { await store.load(env.api) }
        } catch let scopeError as RequestScopeError {
            withAnimation(.snappy) { undoSend = nil }
            showToast(scopeError.localizedDescription)
        } catch {
            // Keep the banner so the user can retry within the window.
            showToast("Couldn't undo. \(error.localizedDescription)")
        }
    }

    /// Applies a reply's approved follow-up pause after the server accepted the reply, and says what happened.
    private func applyFollowUpPause(_ plan: UniboxFollowUpPausePlan) async {
        let outcome = await plan.apply(env)
        // Another workspace or sign-in is on screen: nothing about this one is shown there.
        guard plan.scope == actionScope else { return }
        if outcome.hasProblem {
            noteFollowUp(outcome.message)
        } else if outcome.paused.isEmpty {
            showToast("Their follow-ups were already on hold")
        } else if outcome.alreadyHeld.isEmpty, outcome.nothingToPause.isEmpty {
            showToast(plan.until == nil ? "Follow-ups paused until you resume them" : "Follow-ups paused \(plan.choice.label.lowercased())")
        } else {
            noteFollowUp(outcome.message)
        }
    }

    private func noteFollowUp(_ text: String) {
        followUpNotice = [followUpNotice, text].compactMap { $0 }.joined(separator: "\n\n")
    }

    private func showToast(_ text: String) {
        toastPulse += 1
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { toast = text }
        let shown = toastPulse
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard shown == toastPulse else { return }
            withAnimation(.snappy) { toast = nil }
        }
    }
}

/// An instant reply waiting out its undo window: the queued task, the moment
/// it fires, and the composer snapshot to restore on undo.
private struct ReplyUndoSend {
    let taskID: String
    let scheduledAt: Date
    let snapshot: UniboxReplySnapshot
    /// The member, workspace, sign-in and server the reply went out under; undo acts only there.
    let scope: UniboxActionScope
    /// The mailbox it went out from.
    let mailboxID: String?

    private struct Key: Hashable {
        let userID: String
        let orgID: String
        let origin: String
        let identity: Int
        let thread: String

        init(_ thread: String, _ scope: UniboxActionScope) {
            userID = scope.owner.userID
            orgID = scope.owner.orgID
            origin = scope.origin
            identity = scope.identity
            self.thread = thread
        }
    }

    private struct Recovery {
        let snapshot: UniboxReplySnapshot
        let until: Date
    }

    /// Keyed by conversation and scope so a rebuilt view still offers undo and no account's reply shows under another.
    @MainActor private static var windows: [Key: ReplyUndoSend] = [:]
    /// Replies whose send was cancelled after the screen moved on, reopened where they were written.
    @MainActor private static var recoveries: [Key: Recovery] = [:]

    @MainActor static func pending(thread: String, mailbox: String?, scope: UniboxActionScope) -> ReplyUndoSend? {
        prune(for: scope)
        guard let undo = windows[Key(thread, scope)] else { return nil }
        // The same conversation opened from another mailbox is another reply's context.
        if let mailbox, let sent = undo.mailboxID, mailbox != sent { return nil }
        return undo
    }

    @MainActor static func remember(_ undo: ReplyUndoSend?, thread: String, scope: UniboxActionScope) {
        prune(for: scope)
        if let undo, undo.scope != scope { return }
        windows[Key(thread, scope)] = undo
    }

    @MainActor static func keepRecovery(_ snapshot: UniboxReplySnapshot, thread: String, scope: UniboxActionScope) {
        recoveries[Key(thread, scope)] = Recovery(snapshot: snapshot, until: .now.addingTimeInterval(3600))
    }

    @MainActor static func takeRecovery(thread: String, scope: UniboxActionScope) -> UniboxReplySnapshot? {
        prune(for: scope)
        return recoveries.removeValue(forKey: Key(thread, scope))?.snapshot
    }

    /// Drops expired windows, and everything from another sign-in, member or server.
    @MainActor private static func prune(for scope: UniboxActionScope) {
        let now = Date.now
        windows = windows.filter { key, undo in
            undo.scheduledAt > now && key.identity == scope.identity && key.origin == scope.origin && key.userID == scope.owner.userID
        }
        recoveries = recoveries.filter { key, recovery in
            recovery.until > now && key.identity == scope.identity && key.origin == scope.origin && key.userID == scope.owner.userID
        }
    }
}

extension EnvironmentValues {
    /// Bumped by the list to open the composer of the thread already on screen.
    @Entry var threadReplyRequest = 0
    /// Set by the list: a server-confirmed read change on a thread screen, whether unread remains, and its scope.
    @Entry var uniboxThreadSeen: (@MainActor (String, Bool, UniboxActionScope) -> Void)? = nil
    /// Set by the list: a conversation filed from its own screen, so the list drops it and can offer Undo.
    @Entry var uniboxThreadFiled: (@MainActor (String, UniboxFilingFolder) -> Void)? = nil
}

// MARK: - Message row

/// One flat, full-width message: avatar hangs on a connector rail that links
/// the conversation top to bottom, a hairline divider separates rows, a
/// "Replying to" reference names the quoted message, unread carries a sky dot,
/// and expanded messages get their own tool row (reply / copy / read state).
private struct UniboxMessageRow: View {
    @Environment(AppEnvironment.self) private var env
    let message: UniboxMessage
    let store: UniboxThreadStore
    let isFirst: Bool
    let isLast: Bool
    let repliedTo: UniboxMessage?
    var onReply: (() -> Void)?
    var onAIReply: (() -> Void)?
    var onForward: (() -> Void)?
    /// This row's reply or forward is being prepared (its headers loading).
    var opening = false
    /// Some reply is being prepared, so reply and forward wait.
    var actionsBusy = false
    /// Read state is shared by the workspace, so a read-only member leaves it alone.
    var canMarkSeen = true
    /// Says why a read-state change did not happen; the dot only moves once the server agreed.
    var onSeenFailed: (String) -> Void = { _ in }
    let onJump: (String) -> Void

    @State private var showDetails = false
    @State private var copied = false
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Rail geometry hangs off the 36pt avatar at (16, 14).
    private static let avatarSize: CGFloat = 36
    private static let contentInset: CGFloat = 16 + avatarSize + 12
    private static let railX: CGFloat = 16 + avatarSize / 2

    private var detail: UniboxMessageDetail? { store.bodies[message.id] }
    private var isUnread: Bool { message.seen == false }
    private var isFromMe: Bool { Self.fromMe(message, store: store) }
    private var expanded: Bool { store.expandedIDs.contains(message.id) }

    /// A message sent from the org's own mailbox reads as "You".
    static func fromMe(_ message: UniboxMessage, store: UniboxThreadStore) -> Bool {
        let sender = message.senderBare.lowercased()
        guard !sender.isEmpty else { return false }
        let mine = (store.thread.mailboxEmail ?? store.replyAccountEmail ?? "").lowercased()
        return !mine.isEmpty && sender == mine
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let repliedTo { referenceLink(repliedTo) }
            header
                .contentShape(Rectangle())
                .onTapGesture { toggle() }
                // Reply and forward reach a collapsed message too, by long press or VoiceOver's actions.
                .contextMenu {
                    if let onReply {
                        Button(action: onReply) { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                            .disabled(actionsBusy)
                    }
                    if let onForward {
                        Button(action: onForward) { Label("Forward", systemImage: "arrowshape.turn.up.right") }
                            .disabled(actionsBusy)
                    }
                }
                .accessibilityAction(named: expanded ? "Collapse" : "Expand") { toggle() }
                .accessibilityActions {
                    if let onReply, !actionsBusy { Button("Reply", action: onReply) }
                    if let onForward, !actionsBusy { Button("Forward", action: onForward) }
                }
            if expanded {
                if showDetails, let detail {
                    detailBlock(detail)
                }
                if let detail {
                    // Remote images wait for "Load images" on this message, sent copies included.
                    MailMessageBody(
                        messageKey: message.id,
                        html: detail.bodyHTML,
                        plain: detail.bodyPlain,
                        sentCopy: isFromMe,
                        height: Binding(
                            get: { store.bodyHeights[message.id] ?? 40 },
                            set: { store.bodyHeights[message.id] = $0 }
                        )
                    )
                    toolsRow
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading message")
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                }
            } else {
                Text(message.snippet ?? "")
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(2)
                    .contentShape(Rectangle())
                    .onTapGesture { toggle() }
            }
        }
        .padding(.leading, Self.contentInset)
        .padding(.trailing, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topLeading) {
            WAvatar(name: message.senderDisplay, seed: message.senderBare, size: Self.avatarSize)
                .padding(.leading, 16)
                .padding(.top, 14)
        }
        .background(alignment: .leading) { rail }
        .overlay(alignment: .bottom) {
            if !isLast {
                Hairline().padding(.leading, Self.contentInset)
            }
        }
        .task(id: expanded) {
            if expanded { await store.loadBody(env.api, messageID: message.id) }
        }
    }

    /// The connector between avatars. Segments stop at the avatar's edges
    /// (the avatar fill is translucent, so a through-line would show inside it):
    /// a stub from the row top to the avatar unless first, and a run from the
    /// avatar to the row bottom unless last. Skipped for singletons.
    @ViewBuilder
    private var rail: some View {
        if !(isFirst && isLast) {
            VStack(spacing: 0) {
                railSegment
                    .frame(height: 14)
                    .opacity(isFirst ? 0 : 1)
                Color.clear.frame(width: 2, height: Self.avatarSize)
                if isLast {
                    Spacer(minLength: 0)
                } else {
                    railSegment.frame(maxHeight: .infinity)
                }
            }
            .padding(.leading, Self.railX - 1)
        }
    }

    private var railSegment: some View {
        Rectangle()
            .fill(WTheme.hairlineStrong)
            .frame(width: 2)
    }

    /// Small "Replying to X" reference naming the quoted message; tapping
    /// scrolls the stack to it.
    private func referenceLink(_ target: UniboxMessage) -> some View {
        Button {
            onJump(target.id)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.turn.up.left")
                    .font(.system(size: 9, weight: .medium))
                Text("Replying to \(Self.fromMe(target, store: store) ? "you" : target.senderDisplay)")
                    .lineLimit(1)
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(WTheme.inkTertiary)
        }
        .buttonStyle(.plain)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(isFromMe ? "You" : message.senderDisplay)
                        .font(.system(size: 15, weight: isUnread ? .semibold : .medium))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    if isFromMe {
                        Image(systemName: "arrowshape.turn.up.left.fill")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                }
                if expanded {
                    Button {
                        withAnimation(.snappy) { showDetails.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text(message.recipientBare.isEmpty ? message.senderBare : "to \(message.recipientBare)")
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .rotationEffect(.degrees(showDetails ? 180 : 0))
                        }
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkSecondary)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(message.recipientBare.isEmpty ? message.senderBare : "to \(message.recipientBare)")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 5) {
                Text(UniboxFormat.listTime(message.internalDate))
                    .font(.system(size: 13, weight: isUnread ? .semibold : .regular))
                    .monospacedDigit()
                    .foregroundStyle(isUnread ? WTheme.ink : WTheme.inkTertiary)
                if isUnread {
                    Circle().fill(WTheme.accent).frame(width: 7, height: 7)
                }
            }
        }
    }

    /// Per-message tools under the body: reply as the primary, then quiet
    /// copy and read-state controls. Replaces the old bottom action bar.
    /// At accessibility sizes the reply buttons stack above the quiet tools, so none is pushed off a phone.
    @ViewBuilder
    private var toolsRow: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                replyButtons(short: false)
                HStack(spacing: 10) { quietTools }
            }
        } else {
            // A narrow phone gets the shorter AI label instead of a wrapped one.
            ViewThatFits(in: .horizontal) {
                toolsLine(short: false)
                toolsLine(short: true)
            }
        }
    }

    private func toolsLine(short: Bool) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) { replyButtons(short: short) }
            Spacer(minLength: 0)
            quietTools
        }
    }

    @ViewBuilder
    private func replyButtons(short: Bool) -> some View {
        if let onReply {
            Button(action: onReply) {
                HStack(spacing: 6) {
                    if opening {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrowshape.turn.up.left")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    Text("Reply")
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(OutlineButtonStyle(size: .small))
            .disabled(actionsBusy)
            .accessibilityLabel("Reply to \(isFromMe ? "your message" : message.senderDisplay)")
        }
        if let onAIReply {
            Button(action: onAIReply) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(WTheme.accent)
                    Text(short ? "AI draft" : "Draft with AI")
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(OutlineButtonStyle(size: .small))
            .disabled(actionsBusy)
            .accessibilityLabel("Draft with AI")
        }
    }

    @ViewBuilder
    private var quietTools: some View {
            Button(action: copyBody) {
                toolIcon(copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(TapScaleStyle())
            .accessibilityLabel("Copy message text")
            Menu {
                if let onForward {
                    Button(action: onForward) {
                        Label("Forward", systemImage: "arrowshape.turn.up.right")
                    }
                    .disabled(actionsBusy)
                }
                if canMarkSeen {
                    Button {
                        let markRead = isUnread
                        Task {
                            do {
                                try await store.setSeen(env.api, messageID: message.id, seen: markRead)
                            } catch {
                                onSeenFailed("Couldn't mark it as \(markRead ? "read" : "unread"). \(error.localizedDescription)")
                            }
                        }
                    } label: {
                        Label(
                            isUnread ? "Mark as read" : "Mark as unread",
                            systemImage: isUnread ? "envelope.open" : "envelope.badge"
                        )
                    }
                    .disabled(store.seenInFlight.contains(message.id))
                }
                Button {
                    withAnimation(.snappy) { showDetails.toggle() }
                } label: {
                    Label(showDetails ? "Hide details" : "View details", systemImage: "info.circle")
                }
                Button(action: copyBody) {
                    Label("Copy text", systemImage: "doc.on.doc")
                }
            } label: {
                toolIcon("ellipsis")
            }
            .accessibilityLabel("More message actions")
    }

    private func toolIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(WTheme.inkSecondary)
            .frame(width: 34, height: 34)
            .background(WTheme.raised, in: Circle())
            .overlay(Circle().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
            // A 44pt target around the 34pt circle.
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private func copyBody() {
        UIPasteboard.general.string = detail?.bodyPlain ?? message.snippet ?? ""
        withAnimation(.snappy) { copied = true }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(.snappy) { copied = false }
        }
    }

    /// Gmail-style "details" block: full addressing + exact timestamp.
    private func detailBlock(_ detail: UniboxMessageDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            detailRow("From", detail.from?.joined(separator: ", "))
            detailRow("To", detail.to?.joined(separator: ", "))
            detailRow("Cc", detail.cc?.joined(separator: ", "))
            detailRow("Date", UniboxFormat.absoluteTime(detail.internalDate ?? detail.date))
            detailRow("Subject", detail.subject)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
        )
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    @ViewBuilder
    private func detailRow(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Text(label)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
                    .frame(width: 56, alignment: .leading)
                    .padding(.top, 1.5)
                Text(value)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func toggle() {
        withAnimation(.snappy) {
            if expanded {
                store.expandedIDs.remove(message.id)
            } else {
                store.expandedIDs.insert(message.id)
            }
        }
    }
}

// MARK: - Contact panel

/// CRM side panel: resolves the outside party to a contact (address, then conversation for aliases); refusals say so, not "not found".
private struct UniboxContactPanel: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let email: String
    let threadID: String
    let mailboxID: String?
    var mailboxEmail: String? = nil
    /// The outside party's own From header, for a name to suggest when adding them.
    var senderHeader: String? = nil
    /// The outside party wrote in this conversation, so a match through it means another address.
    let wroteBack: Bool
    let scope: UniboxActionScope?

    private enum Phase {
        case loading
        case found(Contact, match: String?)
        case missing
        case failed(String)
    }

    @State private var phase = Phase.loading
    @State private var showAdd = false

    /// The conversation's mailbox and thread, handed to the contact screen so a new deal can be attributed to them.
    private var conversation: ContactConversationContext? {
        guard let mailboxID, !mailboxID.isEmpty, !threadID.isEmpty else { return nil }
        return ContactConversationContext(mailboxID: mailboxID, mailboxEmail: mailboxEmail, threadID: threadID)
    }

    /// Adding is offered only for a valid bare address, to a member who manages contacts, while the lookup's scope holds.
    private var canAdd: Bool {
        scope != nil && ContactAccess.canManage(env.session) && ContactConversationAddSheet.canOffer(email)
    }

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .loading:
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .found(contact, match):
                    ContactDetailView(contact: contact) { _ in } onDeleted: { _ in
                        dismiss()
                    }
                    .environment(\.contactConversation, conversation)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if let note = matchNote(contact, match: match) {
                            Label(note, systemImage: match == "thread" ? "arrow.triangle.branch" : "checkmark.circle")
                                .font(.system(size: 12.5))
                                .foregroundStyle(WTheme.inkSecondary)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(WTheme.surface)
                        }
                    }
                case .missing:
                    VStack(spacing: 14) {
                        IconTile(symbol: "person.crop.circle.badge.questionmark", tone: .slate, size: 54)
                        Text("Not in contacts")
                            .displayFont(17)
                            .foregroundStyle(WTheme.ink)
                        Text(email)
                            .font(.system(size: 14))
                            .foregroundStyle(WTheme.inkSecondary)
                            .textSelection(.enabled)
                        Text("No contact has this address, and this conversation isn't a campaign's reply to one.")
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkTertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                        if canAdd {
                            Button {
                                showAdd = true
                            } label: {
                                Label("Add as contact", systemImage: "person.crop.circle.badge.plus")
                            }
                            .buttonStyle(.borderedProminent)
                            .padding(.top, 4)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .failed(message):
                    ErrorStateView(title: "Couldn't look up this contact", message: message) {
                        await lookup()
                    }
                }
            }
            .background(WTheme.canvas)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDragIndicator(.visible)
        .task(id: env.session.shellIdentity) { await lookup() }
        .onChange(of: env.session.shellIdentity) { showAdd = false }
        .sheet(isPresented: $showAdd) {
            if let scope {
                ContactConversationAddSheet(email: email, senderHeader: senderHeader, scope: scope) { created in
                    await lookup()
                    // The lookup may not see the new row yet; the contact just returned is this address's.
                    if case .missing = phase, await scope.isCurrent(env) { phase = .found(created, match: "email") }
                }
            }
        }
    }

    /// How the contact was found, so a match through the conversation is never mistaken for the sender's address.
    private func matchNote(_ contact: Contact, match: String?) -> String? {
        switch match {
        case "thread":
            let address = contact.email.map { " (\($0))" } ?? ""
            return wroteBack
                ? "Matched through this conversation: a campaign emailed this contact\(address), and the reply came from \(email)."
                : "Matched through this conversation: a campaign emailed this contact\(address)."
        case "email":
            return "Matched by the address \(email)."
        default:
            return nil
        }
    }

    private func lookup() async {
        guard let scope, await scope.isCurrent(env) else {
            phase = .failed(RequestScopeError.workspaceChanged.localizedDescription)
            return
        }
        phase = .loading
        var query: [String: String?] = ["email": email]
        // The conversation lets a reply from an alias resolve to the lead; only the inbox's own key travels.
        if !threadID.isEmpty { query["thread_id"] = threadID }
        if let mailboxID, !mailboxID.isEmpty { query["account_id"] = mailboxID }
        do {
            let envelope: ContactLookupEnvelope = try await scope.run { try await env.api.get("contacts/lookup", query: query) }
            guard await scope.isCurrent(env) else { return }
            if let contact = envelope.contact {
                phase = .found(contact, match: envelope.match)
            } else {
                phase = .missing
            }
        } catch is CancellationError {
            return
        } catch {
            guard await scope.isCurrent(env) else { return }
            phase = .failed(error.localizedDescription)
        }
    }
}

// MARK: - Label chip

struct LabelChip: View {
    let label: UniboxLabel

    private var tint: Color { Color(uniboxHex: label.color) ?? WTheme.accent }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(label.title ?? "Label")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WTheme.ink)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(WTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
    }
}

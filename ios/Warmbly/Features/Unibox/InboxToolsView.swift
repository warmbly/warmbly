import SwiftUI
import UIKit

/// Inbox tools beyond one thread: agent switch, pending drafts, snoozes, scheduled sends, reply rules, tagging review.
struct InboxToolsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var agent = WorkspaceSettingsModel()
    @State private var agentAction = WorkspaceAction()

    private var session: SessionStore { env.session }
    private var managesSettings: Bool { !session.restricted && session.can(.manageSettings) }

    var body: some View {
        List {
            Section {
                InboxAccessSummary()
            }
            if managesSettings {
                Section {
                    InboxAgentSetting(model: agent, action: agentAction)
                } header: {
                    Text("Inbox agent")
                } footer: {
                    Text(InboxAgentSetting.summary(session.aiMetered))
                }
            }
            Section("Queues") {
                if !session.restricted {
                    NavigationLink { AgentDraftQueueView() } label: {
                        WorkspaceRow("Agent drafts", "Review, edit, send or discard", symbol: "sparkles", color: WTheme.special)
                    }
                }
                NavigationLink { SnoozedThreadsView() } label: {
                    WorkspaceRow("Snoozed", "Threads hidden until a time you chose", symbol: "moon.zzz", color: WTheme.warning)
                }
                NavigationLink { UniboxScheduledView() } label: {
                    WorkspaceRow("Scheduled sends", "Replies and messages waiting to go out", symbol: "clock", color: WTheme.accentDeep)
                }
            }
            if managesSettings || (!session.restricted && session.can(.viewAnalytics)) {
                Section("Rules and tagging") {
                    if managesSettings {
                        NavigationLink { OutreachSettingsView() } label: {
                            WorkspaceRow("Reply rules", "Reply intent, inbox tagging, holds and suppression",
                                         symbol: "line.3.horizontal.decrease.circle", color: WTheme.positive)
                        }
                    }
                    if session.can(.viewAnalytics) {
                        NavigationLink { InboxTaggingReviewView() } label: {
                            WorkspaceRow("Tagging review", "How incoming replies were read and acted on",
                                         symbol: "tag", color: .indigo)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Inbox tools")
        .navigationBarTitleDisplayMode(.inline)
        .workspaceAction(agentAction)
        // Read only for members who see the switch; a teammate's change arrives as a settings pulse.
        .task(id: managesSettings ? session.shellIdentity : nil) { if managesSettings { await agent.load(env) } }
        .onChange(of: env.realtime.pulse(for: .settings)) { if managesSettings { Task { await agent.load(env) } } }
    }
}

/// What this member can do in the shared inbox, stated once so disabled actions make sense.
private struct InboxAccessSummary: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        let session = env.session
        let acts = session.canAct(.accessUnibox)
        if session.restricted {
            WorkspaceRow(acts ? "Shared mailboxes: can reply" : "Shared mailboxes: view only",
                         acts ? "You can reply, label, archive and snooze in the mailboxes shared with you."
                              : "You can read conversations in the mailboxes shared with you. Ask an admin to change your role to reply.",
                         symbol: acts ? "person.2.badge.key" : "eye", color: acts ? WTheme.positive : WTheme.inkSecondary)
        } else {
            WorkspaceRow("Workspace inbox", acts ? "You can read and act on every connected mailbox." : "You can read the workspace inbox.",
                         symbol: "tray.2", color: WTheme.accentDeep)
        }
    }
}

/// Every pending agent draft in reach, newest first.
struct AgentDraftQueueView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var drafts: [AgentThreadDraft] = []
    @State private var loaded = false
    @State private var issue: String?
    @State private var editing: AgentThreadDraft?
    @State private var sending: AgentThreadDraft?
    @State private var openThread: AgentThreadDraft?
    @State private var discarding: AgentThreadDraft?
    @State private var action = WorkspaceAction()
    /// One approver per draft id, keeping its idempotency key across retries of that draft.
    @State private var approvers: [String: UniboxComposerStore] = [:]
    /// Edited text per draft that has not gone out yet, so a failed or cancelled send keeps it.
    @State private var edits: [String: String] = [:]
    @State private var approveAgain: PendingApproval?
    /// Edits whose draft went before they were sent, memory only for this scope; copied only when the member taps Copy.
    @State private var recovered: [Recovery] = []
    /// The member, workspace, sign-in and server the queue's state belongs to.
    @State private var scope: UniboxActionScope?

    private struct Recovery: Identifiable {
        let id = UUID()
        let draft: AgentThreadDraft
        let text: String
    }

    private struct PendingApproval: Identifiable {
        let draft: AgentThreadDraft
        let text: String
        var id: String { draft.id }
    }

    private var canAct: Bool { env.session.canAct(.accessUnibox) }

    /// Short enough that the confirmation shows all of it; longer drafts are reviewed in the editor.
    private static func fitsConfirmation(_ draft: AgentThreadDraft) -> Bool {
        draft.body.count <= 280 && draft.body.filter(\.isNewline).count <= 4
    }

    var body: some View {
        withScopeEffects
    }

    private var draftList: some View {
        List {
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
            }
            if !recovered.isEmpty {
                Section {
                    ForEach(recovered) { item in recoveryRow(item) }
                } header: {
                    Text("Your unsent edits")
                } footer: {
                    Text("Kept on this device only while this workspace stays open.")
                }
            }
            ForEach(drafts) { draft in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(draft.toAddr).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer()
                        if let intent = draft.intent {
                            Text(intent.label).font(.caption.weight(.medium)).foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                    Text(draft.subject.isEmpty ? "(no subject)" : draft.subject).font(.subheadline).lineLimit(1)
                    Text(edits[draft.id] ?? draft.body).font(.footnote).foregroundStyle(WTheme.inkSecondary).lineLimit(4)
                    if let status = approvers[draft.id]?.attempt.status {
                        Label(status, systemImage: "questionmark.circle")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(WTheme.warning)
                    } else if edits[draft.id] != nil {
                        Label("Your edits, not sent", systemImage: "pencil")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(WTheme.warning)
                    }
                }
                .padding(.vertical, 4)
                .swipeActions(edge: .trailing) {
                    if canAct {
                        Button("Discard", role: .destructive) { discarding = draft }
                    }
                }
                .swipeActions(edge: .leading) {
                    if canAct {
                        Button("Send", systemImage: "paperplane") { quickSend(draft) }.tint(WTheme.accent)
                    }
                }
                .contextMenu {
                    Button("Open conversation", systemImage: "bubble.left.and.bubble.right") { openThread = draft }
                    if canAct {
                        Button("Send", systemImage: "paperplane") { quickSend(draft) }
                        Button("Edit and send", systemImage: "pencil") { editing = draft }
                        Button("Discard", systemImage: "trash", role: .destructive) { discarding = draft }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { if canAct { editing = draft } else { openThread = draft } }
            }
        }
    }

    private var withListEffects: some View {
        draftList
            .listStyle(.insetGrouped)
            .overlay {
                if !loaded, issue == nil { ProgressView() }
                else if loaded, drafts.isEmpty, issue == nil {
                    ContentUnavailableView("No drafts waiting", systemImage: "sparkles",
                                           description: Text("When the inbox agent drafts a reply, it waits here for review."))
                }
            }
            .navigationTitle("Agent drafts")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: env.session.currentOrgID) { await load() }
            .refreshable { await load() }
            .onChange(of: env.realtime.pulse(for: .unibox)) { Task { await load() } }
    }

    private var withConfirmations: some View {
        withListEffects
            .confirmationDialog("Send this reply?", isPresented: Binding(get: { sending != nil }, set: { if !$0 { sending = nil } }),
                                titleVisibility: .visible, presenting: sending) { draft in
                Button("Send to \(draft.toAddr)") { approve(draft, text: draft.body) }
                Button("Cancel", role: .cancel) {}
            } message: { draft in
                Text("Subject: \(draft.subject.isEmpty ? "(no subject)" : draft.subject)\n\n\(draft.body)\n\nIt goes out exactly as shown, from the mailbox that received the reply.")
            }
            .confirmationDialog("Send this reply again?", isPresented: Binding(get: { approveAgain != nil }, set: { if !$0 { approveAgain = nil } }),
                                titleVisibility: .visible, presenting: approveAgain) { pending in
                Button("Send as a new reply") {
                    approvers[pending.draft.id]?.sendAgainAnyway()
                    approve(pending.draft, text: pending.text)
                }
                Button("Open conversation") { openThread = pending.draft }
                Button("Don't send", role: .cancel) {}
            } message: { pending in
                Text(approvers[pending.draft.id]?.attempt.outcomeUnknown != false
                     ? "Warmbly couldn't confirm whether the last attempt went out. Open the conversation first: if it did, the recipient gets this twice."
                     : "The last attempt may already have gone out, and the text changed since. Sending now is a new reply: if the first went out, the recipient gets both. To check instead, send the earlier text unchanged.")
            }
            .confirmationDialog("Discard this drafted reply?", isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } }),
                                titleVisibility: .visible, presenting: discarding) { draft in
                Button("Discard", role: .destructive) { discard(draft) }
            } message: { draft in
                Text(edits[draft.id] != nil ? "Your edits are discarded too. Nothing was sent." : "Nothing was sent. The conversation stays as it is.")
            }
    }

    private var withScopeEffects: some View {
        withConfirmations
            .sheet(item: $editing) { draft in
                AgentDraftEditor(draft: draft, initialText: edits[draft.id], onOpenThread: { openThread = draft }, onKeep: { text in
                    edits[draft.id] = text == draft.body ? nil : text
                }) { text in
                    edits[draft.id] = text == draft.body ? nil : text
                    approve(draft, text: text)
                }
            }
            .onChange(of: env.session.currentOrgID) { resetForScope() }
            .onChange(of: env.session.user?.id) { resetForScope() }
            .task(id: env.session.shellIdentity) {
                // A sign-in or server change keeps the org id but is another scope: nothing typed under the old one stays.
                let current = await UniboxActionScope.current(env)
                if scope != nil, current != scope { resetForScope() }
                scope = current
            }
            .navigationDestination(isPresented: Binding(get: { openThread != nil }, set: { if !$0 { openThread = nil } })) {
                if let draft = openThread {
                    UniboxThreadView(threadID: draft.threadID, subject: draft.subject)
                }
            }
            .workspaceAction(action)
    }

    private func load() async {
        let org = env.session.currentOrgID
        do {
            let list: AgentDraftList = try await env.api.get("unibox/agent-drafts")
            guard org == env.session.currentOrgID else { return }
            let pending = list.data.filter { $0.status == "pending" }
            // A draft whose approval may have gone out stays, so its unchanged retry can ask how it ended.
            let uncertain = drafts.filter { draft in
                approvers[draft.id]?.attempt.mayHaveSent == true && !pending.contains { $0.id == draft.id }
            }
            drafts = uncertain + pending
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            if org == env.session.currentOrgID { issue = error.localizedDescription }
        }
        loaded = true
    }

    /// Long drafts open in the editor, so what is approved is always what was read in full.
    private func quickSend(_ draft: AgentThreadDraft) {
        if edits[draft.id] == nil, Self.fitsConfirmation(draft) { sending = draft } else { editing = draft }
    }

    /// Approves `text` only after confirming the server still holds `reviewed`; a possibly-sent approval retries only unchanged.
    private func approve(_ reviewed: AgentThreadDraft, text: String) {
        if let problem = AgentDraftApproval.problem(text) {
            action.error = problem
            return
        }
        let approver = approvers[reviewed.id] ?? UniboxComposerStore()
        approvers[reviewed.id] = approver
        let approval = AgentDraftApproval.request(reviewed, text: text)
        if approver.needsConfirmation(draftID: reviewed.id, request: approval) {
            approveAgain = PendingApproval(draft: reviewed, text: text)
            return
        }
        // An unanswered retry of the same draft and text: the server's record decides, so the review check is first-attempt only.
        let retrying = approver.attempt.mayHaveSent
        let org = env.session.currentOrgID
        action.run {
            let check: AgentDraftApproval.Check = retrying ? .same : try await AgentDraftApproval.check(env.api, reviewed: reviewed)
            switch check {
            case .same, .unverified:
                break
            case let .changed(current):
                replace(reviewed.id, with: current)
                throw WorkspaceIssue("This draft changed just before sending, so nothing was sent. \(current.changes(since: reviewed)) Review it and send again.")
            case let .replaced(current):
                replace(reviewed.id, with: current)
                throw WorkspaceIssue("This draft was replaced by a newer one, so nothing was sent. \(current.changes(since: reviewed)) Review the new one and send again.")
            case .gone:
                drafts.removeAll { $0.id == reviewed.id }
                if keepRecovery(reviewed) {
                    throw WorkspaceIssue("This draft was already sent or dismissed, so nothing was sent. Your edits are kept at the top of this list.")
                }
                throw WorkspaceIssue("This draft was already sent or dismissed, so nothing was sent.")
            }
            do {
                _ = try await approver.approve(env.api, draftID: reviewed.id, request: approval)
            } catch UniboxSendError.draftChanged {
                // The claim refused a newer version: show it in place, edits kept, for a fresh review.
                guard org == env.session.currentOrgID else { throw UniboxSendError.draftChanged }
                if case let .changed(current)? = try? await AgentDraftApproval.check(env.api, reviewed: reviewed),
                   org == env.session.currentOrgID {
                    replace(reviewed.id, with: current)
                    approvers[reviewed.id] = nil
                    throw WorkspaceIssue("This draft changed just before sending, so nothing was sent. \(current.changes(since: reviewed)) Review it and send again.")
                }
                throw UniboxSendError.draftChanged
            } catch UniboxSendError.alreadyHandled {
                drafts.removeAll { $0.id == reviewed.id }
                if keepRecovery(reviewed) {
                    throw WorkspaceIssue("This draft was already sent or dismissed, so nothing was sent. Your edits are kept at the top of this list.")
                }
                throw UniboxSendError.alreadyHandled
            }
            guard org == env.session.currentOrgID else { return }
            drafts.removeAll { $0.id == reviewed.id }
            edits[reviewed.id] = nil
            approvers[reviewed.id] = nil
            action.notice = "Reply queued to \(reviewed.toAddr)."
        }
    }

    /// Moves the member's unsent edits of a draft that went away into the recovery list; true when there were some.
    private func keepRecovery(_ draft: AgentThreadDraft) -> Bool {
        guard let edited = edits.removeValue(forKey: draft.id),
              !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        recovered.insert(Recovery(draft: draft, text: edited), at: 0)
        return true
    }

    /// Forgets everything typed or attempted under the previous member, workspace, sign-in or server.
    private func resetForScope() {
        approvers = [:]
        edits = [:]
        recovered = []
        editing = nil
        sending = nil
        discarding = nil
        approveAgain = nil
        openThread = nil
    }

    private func recoveryRow(_ item: Recovery) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("The draft to \(item.draft.toAddr) was sent or dismissed before your edits went out.",
                  systemImage: "exclamationmark.bubble")
                .font(.footnote)
            Text(item.text)
                .font(.footnote)
                .foregroundStyle(WTheme.inkSecondary)
                .lineLimit(4)
                .textSelection(.enabled)
            HStack(spacing: 14) {
                Button("Open conversation") { openThread = item.draft }
                // Only on this tap, and kept off other devices.
                Button("Copy") { UIPasteboard.general.setItems([["public.utf8-plain-text": item.text]], options: [.localOnly: true]) }
                Spacer(minLength: 0)
                Button("Dismiss") { withAnimation(.snappy) { recovered.removeAll { $0.id == item.id } } }
                    .foregroundStyle(WTheme.inkSecondary)
            }
            .font(.footnote.weight(.medium))
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    /// Puts the server's newer version in place of the one reviewed; the member's edits stay with it.
    private func replace(_ id: String, with current: AgentThreadDraft) {
        if let edited = edits.removeValue(forKey: id) { edits[current.id] = edited }
        drafts.removeAll { $0.id == current.id && current.id != id }
        if let index = drafts.firstIndex(where: { $0.id == id }) {
            drafts[index] = current
        } else {
            drafts.insert(current, at: 0)
        }
    }

    private func discard(_ draft: AgentThreadDraft) {
        let snapshot = drafts
        drafts.removeAll { $0.id == draft.id }
        action.run {
            do {
                try await env.api.change(.post, "unibox/agent-drafts/\(draft.id)/discard")
                edits[draft.id] = nil
            } catch let APIError.server(status, _) where status == 404 {
                // Already sent or dismissed by someone else: it is gone either way.
                edits[draft.id] = nil
            } catch {
                drafts = snapshot
                throw error
            }
        }
    }
}

private struct AgentDraftEditor: View {
    @Environment(\.dismiss) private var dismiss
    let draft: AgentThreadDraft
    let onOpenThread: () -> Void
    /// Keeps unsent edits with the queue when the sheet closes without sending.
    let onKeep: (String) -> Void
    let send: (String) -> Void
    @State private var text: String
    @State private var confirming = false
    @State private var confirmLeave = false
    @State private var sent = false

    init(draft: AgentThreadDraft, initialText: String? = nil, onOpenThread: @escaping () -> Void,
         onKeep: @escaping (String) -> Void, send: @escaping (String) -> Void) {
        self.draft = draft
        self.onOpenThread = onOpenThread
        self.onKeep = onKeep
        self.send = send
        _text = State(initialValue: initialText ?? draft.body)
    }

    private var problem: String? { AgentDraftApproval.problem(text) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("To", value: draft.toAddr)
                    LabeledContent("Subject", value: draft.subject)
                    Button("Open conversation", systemImage: "bubble.left.and.bubble.right") {
                        if text == draft.body { dismiss(); onOpenThread() } else { confirmLeave = true }
                    }
                }
                Section {
                    TextEditor(text: $text).frame(minHeight: 240)
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let problem, AgentDraftApproval.length(text) > 0 {
                            Text(problem).foregroundStyle(WTheme.negative)
                        }
                        Text("Sent as plain text, exactly as written here. \(AgentDraftApproval.length(text).formatted()) of \(AgentDraftApproval.bodyLimit.formatted()) characters.")
                        if text != draft.body {
                            Button("Revert to the agent's draft") { text = draft.body }
                        }
                    }
                    .font(.footnote)
                }
            }
            .navigationTitle("Review draft")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { confirming = true }
                        .disabled(problem != nil)
                }
            }
            .confirmationDialog("Send this reply to \(draft.toAddr)?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Send") {
                    sent = true
                    send(text)
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("If sending fails, your edits stay with this draft.")
            }
            .confirmationDialog("Leave your edits?", isPresented: $confirmLeave, titleVisibility: .visible) {
                Button("Keep edits and open") { dismiss(); onOpenThread() }
            } message: {
                Text("Your edits stay with this draft in the queue. Nothing is sent.")
            }
        }
        .onDisappear { if !sent { onKeep(text) } }
    }
}

// MARK: - Snoozes

/// The caller's own snoozes (`GET /unibox/snoozes` is per member), with wake-now.
struct SnoozedThreadsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var action = WorkspaceAction()
    @State private var woken: Set<String> = []
    /// Subject and sender per thread, read once so a reload does not refetch them.
    @State private var previews: [String: SnoozedThreadPreview] = [:]

    var body: some View {
        WorkspaceScreen("Snoozed", .init("unibox/snoozes")) { page, load in
            let rows = page.rows.filter { !woken.contains($0.text("thread_id")) }
                .sorted { $0.text("snoozed_until") < $1.text("snoozed_until") }
            Section {
                WorkspaceRows(rows, empty: "Nothing snoozed. Snooze a thread from its menu to hide it until later.") { row in
                    let thread = row.text("thread_id")
                    let until = Self.date(row.text("snoozed_until"))
                    NavigationLink {
                        UniboxThreadView(threadID: thread, subject: previews[thread]?.subject)
                    } label: {
                        SnoozedThreadRow(thread: thread, until: until, preview: previews[thread]) { previews[thread] = $0 }
                    }
                    .swipeActions {
                        if env.session.canAct(.accessUnibox) {
                            Button("Wake") { wake(thread) }.tint(WTheme.accent)
                        }
                    }
                    .contextMenu {
                        if env.session.canAct(.accessUnibox) {
                            Button("Wake now", systemImage: "bell") { wake(thread) }
                        }
                    }
                }
            } footer: {
                Text("A snoozed thread comes back to the inbox at its time, or sooner when a new reply arrives.")
            }
            .onChange(of: env.realtime.pulse(for: .unibox)) { woken = []; load.reload() }
        }
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) { previews = [:]; woken = [] }
    }

    private func wake(_ thread: String) {
        woken.insert(thread)
        action.run {
            do {
                try await env.api.change(.delete, "unibox/snooze", query: ["thread_id": thread])
            } catch {
                woken.remove(thread)
                throw error
            }
        }
    }

    private static func date(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

private struct AgentDraftList: Decodable { var data: [AgentThreadDraft] }

struct SnoozedThreadPreview: Equatable {
    var subject: String
    var from: String
}

/// A snoozed conversation by its subject and sender, read from `GET /unibox/thread`, which marks nothing seen.
private struct SnoozedThreadRow: View {
    @Environment(AppEnvironment.self) private var env
    let thread: String
    let until: Date?
    let preview: SnoozedThreadPreview?
    let onLoad: (SnoozedThreadPreview) -> Void

    private struct Page: Decodable { var data: [UniboxMessage]? }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "moon.zzz")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WTheme.warning)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(preview.map { $0.subject.isEmpty ? "(no subject)" : $0.subject } ?? "Conversation")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                    .redacted(reason: preview == nil ? .placeholder : [])
                if let from = preview?.from, !from.isEmpty {
                    Text(from)
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                }
                Text(until.map { "Back \(UniboxFormat.absoluteTime($0))" } ?? "Snoozed")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkTertiary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .task(id: thread) {
            guard preview == nil else { return }
            guard let page: Page = try? await env.api.get("unibox/thread", query: ["thread_id": thread]),
                  let first = page.data?.first else { return }
            let latest = page.data?.last ?? first
            onLoad(SnoozedThreadPreview(subject: first.subject ?? "", from: latest.senderDisplay))
        }
    }
}

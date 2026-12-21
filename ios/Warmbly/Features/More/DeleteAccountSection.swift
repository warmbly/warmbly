import Foundation
import SwiftUI

/// `GET /me/danger-zone` (`models.DangerZoneStatus`): the account summary and any deletion in its grace window.
struct AccountDangerZone: Decodable, Sendable, Equatable {
    var resourceType: String?
    var resourceID: String?
    var resourceName: String?
    /// The phrase the server compares, trimmed and case-insensitively: the account's email.
    var confirmationHint: String?
    var graceDays: Int?
    var pendingDeletion: PendingAccountDeletion?

    enum CodingKeys: String, CodingKey {
        case resourceType = "resource_type"
        case resourceID = "resource_id"
        case resourceName = "resource_name"
        case confirmationHint = "confirmation_hint"
        case graceDays = "grace_days"
        case pendingDeletion = "pending_deletion"
    }
}

/// `models.ScheduledDeletion`; every field optional and read leniently so an older or partial payload still shows.
struct PendingAccountDeletion: Decodable, Sendable, Equatable {
    var id: String?
    var status: String?
    var reason: String?
    var scheduledAt: Date?
    var executeAfter: Date?
    var graceDays: Int?

    enum CodingKeys: String, CodingKey {
        case id, status, reason
        case scheduledAt = "scheduled_at"
        case executeAfter = "execute_after"
        case graceDays = "grace_days"
    }

    enum Phase: Equatable {
        /// In its grace window; the owner may still cancel.
        case pending
        /// The removal has started; it can no longer be cancelled.
        case running
        case other(String)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
        scheduledAt = try? c.decodeIfPresent(Date.self, forKey: .scheduledAt)
        executeAfter = try? c.decodeIfPresent(Date.self, forKey: .executeAfter)
        graceDays = try? c.decodeIfPresent(Int.self, forKey: .graceDays)
    }

    /// The same fields from a workspace document (`organization/current/danger-zone`).
    init(document: WorkspaceDocument) {
        id = DeletionRequest.nonEmpty(document.text("id"))
        status = DeletionRequest.nonEmpty(document.text("status"))
        reason = DeletionRequest.nonEmpty(document.text("reason").trimmedField)
        scheduledAt = AdminFormat.parse(document.text("scheduled_at"))
        executeAfter = AdminFormat.parse(document.text("execute_after"))
        graceDays = Int(document.text("grace_days"))
    }

    /// An older payload without a status is a pending one, as the server only returns active deletions.
    var phase: Phase {
        switch status?.lowercased() {
        case nil, "pending"?: .pending
        case "executing"?: .running
        case let other?: .other(other)
        }
    }

    /// Something that tells this record apart from a replacement: its id, or for an older payload a date.
    var identifiable: Bool { id != nil || scheduledAt != nil || executeAfter != nil }

    /// Whether this is the record that was reviewed: its id when one was shown, else every date and still no id.
    func isSame(as reviewed: PendingAccountDeletion) -> Bool {
        if let id = reviewed.id { return self.id?.lowercased() == id.lowercased() }
        return id == nil && reviewed.identifiable && scheduledAt == reviewed.scheduledAt && executeAfter == reviewed.executeAfter
    }

    /// The grace window has passed, or its end is unknown, so "not pending" can't prove it was stopped.
    func pastDeadline(_ now: Date = .now) -> Bool {
        guard let executeAfter else { return true }
        return executeAfter <= now
    }
}

// MARK: - Shared helpers (account and workspace deletion)

enum DeletionRequest {
    /// Mirrors the server's `confirmationMatches`: trimmed and case-insensitive, never against an empty phrase.
    static func matches(_ typed: String, _ phrase: String) -> Bool {
        let expected = phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !expected.isEmpty && typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == expected
    }

    /// Whether a write's answer leaves it unknown if the server acted, so it is reconciled by a read, never resent.
    static func isUncertain(_ error: Error) -> Bool {
        if error is CancellationError || error is URLError { return true }
        guard let failure = error as? APIError else { return false }
        switch failure {
        case .network, .decoding: return true
        case let .server(status, _): return status == 408 || status == 499 || status >= 500
        default: return false
        }
    }

    /// Two resource ids name the same thing; an id the older payload left out does not count as a change.
    static func sameResource(_ a: String?, _ b: String?) -> Bool {
        guard let a = nonEmpty(a), let b = nonEmpty(b) else { return true }
        return a.lowercased() == b.lowercased()
    }

    /// What a workspace status says about its pending deletion; a malformed one is never read as none.
    enum PendingRecord {
        case none
        case readable(PendingAccountDeletion)
        case unreadable
    }

    static func pending(in status: WorkspaceDocument) -> PendingRecord {
        switch status["pending_deletion"] {
        case nil, .null?: .none
        case let .object(record)? where !record.isEmpty: .readable(PendingAccountDeletion(document: record))
        default: .unreadable
        }
    }

    static func hasPending(_ status: WorkspaceDocument) -> Bool {
        if case .none = pending(in: status) { return false }
        return true
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

/// Why a reviewed deletion step sent nothing or could not be confirmed.
enum DeletionReviewError: LocalizedError {
    case changed
    case statusUnread
    case unresolved
    case notScheduled
    case noLongerPending
    case stillScheduled
    case notPendingPastDeadline
    case unreadable

    var errorDescription: String? {
        switch self {
        case .changed:
            "The details changed after you reviewed them, so nothing was sent. Review them and try again."
        case .statusUnread:
            "Couldn't check the latest status, so nothing was sent. Try again."
        case .unresolved:
            "We couldn't tell whether the server acted. Check the status before trying again."
        case .notScheduled:
            "No pending deletion is showing yet. The earlier request may still be in flight, so check the status again before trying again. Your entries are kept."
        case .noLongerPending:
            "This deletion is no longer pending, so nothing was sent."
        case .stillScheduled:
            "The deletion is still scheduled. You can try cancelling again."
        case .notPendingPastDeadline:
            "No pending deletion is showing now. If its removal had already started, it couldn't be stopped. Check again later."
        case .unreadable:
            "The scheduled deletion's details couldn't be read, so nothing was sent. Check the status again later."
        }
    }
}

enum DeletionTiming {
    struct Remaining: Equatable {
        let text: String
        let spoken: String
        /// The grace window has passed; the removal has not necessarily run.
        let elapsed: Bool
    }

    static func date(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .shortened) ?? "Not available"
    }

    static func spokenDate(_ date: Date?) -> String {
        date?.formatted(date: .complete, time: .shortened) ?? "Not available"
    }

    /// Time left until `date`; an unknown date is never guessed and a passed one never reads as deleted.
    static func remaining(until date: Date?, now: Date) -> Remaining {
        guard let date else {
            return Remaining(text: "Not available", spoken: "Time remaining isn't available", elapsed: false)
        }
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else {
            return Remaining(text: "Grace period over", spoken: "The grace period is over", elapsed: true)
        }
        let minutes = Int(seconds / 60)
        let days = minutes / 1440, hours = minutes % 1440 / 60, mins = minutes % 60
        var parts: [String] = []
        if days > 0 {
            parts.append(unit(days, "day"))
            if hours > 0 { parts.append(unit(hours, "hour")) }
        } else if hours > 0 {
            parts.append(unit(hours, "hour"))
            if mins > 0 { parts.append(unit(mins, "minute")) }
        } else if mins > 0 {
            parts.append(unit(mins, "minute"))
        } else {
            parts.append("Less than a minute")
        }
        let text = parts.joined(separator: " ")
        return Remaining(text: text, spoken: text + " remaining", elapsed: false)
    }

    private static func unit(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
}

private struct ScheduleAccountDeletionBody: Encodable {
    var confirmation: String
    var reason: String?
}

// MARK: - Account section

/// Deleting the account from the phone: type the email, confirm it is you, and
/// the account is removed after the grace window unless the deletion is cancelled.
struct DeleteAccountSection: View {
    @Environment(AppEnvironment.self) private var env

    private typealias Owner = SessionStore.RememberedDeviceOwner

    private enum Load: Equatable {
        case loading, loaded
        case failed(String)
    }

    /// A write whose answer was unknown and has not been reconciled by a read yet.
    private enum Unresolved {
        case schedule
        /// Carries the record the cancel was sent for, so its result is judged against that one.
        case cancel(PendingAccountDeletion)
    }

    /// Exactly what the member confirmed, for the account, sign-in and server it was read under.
    private struct Review: Equatable {
        let owner: Owner
        let resourceID: String?
        let phrase: String
        let typed: String
        let reason: String
        let graceDays: Int?
    }

    private struct CancelReview: Equatable {
        let owner: Owner
        let resourceID: String?
        let pending: PendingAccountDeletion
    }

    @State private var status: AccountDangerZone?
    @State private var statusOwner: Owner?
    @State private var load: Load = .loading
    /// Bumped by every read and write, so only the newest answer is applied.
    @State private var generation = 0
    @State private var unresolved: Unresolved?
    @State private var expanded = false
    @State private var confirmation = ""
    @State private var reason = ""
    @State private var busy = false
    @State private var review: Review?
    @State private var reauthReview: Review?
    @State private var showReauth = false
    @State private var cancelReview: CancelReview?
    @State private var errorMessage: String?
    @State private var notice: String?
    /// A schedule whose answer was unknown and whose next read showed nothing pending yet.
    @State private var unseenSchedule = false
    @FocusState private var focused: Bool

    private var userID: String? { env.session.user?.id }

    /// The status as last read for the signed-in account, and only if it describes that account.
    private var shown: AccountDangerZone? {
        guard let status, let statusOwner, statusOwner.userID == userID,
              DeletionRequest.sameResource(status.resourceID, userID) else { return nil }
        return status
    }

    private var phrase: String {
        // An older payload without the hint falls back to the email the server compares.
        DeletionRequest.nonEmpty(shown?.confirmationHint) ?? (env.session.user?.email ?? "")
    }

    private var graceText: String {
        guard let days = shown?.graceDays, days > 0 else { return "after the grace period" }
        return "after \(days) day\(days == 1 ? "" : "s")"
    }

    private var confirmationMatches: Bool { DeletionRequest.matches(confirmation, phrase) }

    /// The review the form describes right now, or nil while nothing may be scheduled.
    private var candidate: Review? {
        guard let status = shown, let statusOwner, load == .loaded, unresolved == nil,
              status.pendingDeletion == nil, confirmationMatches else { return nil }
        return Review(owner: statusOwner, resourceID: status.resourceID, phrase: phrase,
                      typed: confirmation.trimmedField, reason: reason.trimmedField, graceDays: status.graceDays)
    }

    var body: some View {
        Group {
            if let pending = shown?.pendingDeletion {
                pendingSection(pending)
            } else if shown != nil, load == .loaded, unresolved == nil {
                requestSection
            } else if case let .failed(message) = load {
                problemSection(message)
            } else if unresolved != nil {
                problemSection("We couldn't tell whether your last request went through.")
            } else {
                loadingSection
            }
        }
        .animation(.snappy, value: expanded)
        .animation(.snappy, value: shown?.pendingDeletion != nil)
        .task(id: userID) { await refresh() }
        .onChange(of: userID) { reset() }
        .sheet(isPresented: $showReauth, onDismiss: { reauthReview = nil }) {
            ReauthSheet(
                reason: "Deleting your account needs a recent sign-in.",
                actionTitle: "Confirm and delete"
            ) {
                guard let again = reauthReview else { return }
                reauthReview = nil
                Task { await submit(again) }
            }
        }
        .confirmationDialog("Delete your account?", isPresented: Binding(
            get: { review != nil },
            set: { if !$0 { review = nil } }
        ), titleVisibility: .visible, presenting: review) { asked in
            Button("Schedule account deletion", role: .destructive) { confirmSchedule(asked) }
            Button("Keep account", role: .cancel) {}
        } message: { _ in
            Text("Your account and every workspace you own are deleted \(graceText) unless you cancel before then.")
        }
        .confirmationDialog("Keep your account?", isPresented: Binding(
            get: { cancelReview != nil },
            set: { if !$0 { cancelReview = nil } }
        ), titleVisibility: .visible, presenting: cancelReview) { asked in
            Button("Cancel deletion") { confirmCancel(asked) }
            Button("Not now", role: .cancel) {}
        } message: { _ in
            Text("The scheduled deletion is cancelled and your account stays as it is.")
        }
        .sensoryFeedback(.error, trigger: errorMessage)
    }

    // MARK: Sections

    private var loadingSection: some View {
        SettingsSection("Delete account") {
            HStack(spacing: 12) {
                ProgressView()
                Text("Checking your account's status…")
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.inkSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .accessibilityElement(children: .combine)
        }
    }

    private func problemSection(_ message: String) -> some View {
        SettingsSection(
            "Delete account",
            footer: "Deleting your account is offered again once its current status is known."
        ) {
            Label {
                Text(message).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .font(.system(size: 15))
            .foregroundStyle(WTheme.negative)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            messageRows
            SettingsButtonRow(title: "Check status again", busy: busy) {
                Task { await refresh() }
            }
        }
    }

    private func pendingSection(_ pending: PendingAccountDeletion) -> some View {
        let running = pending.phase != .pending
        let footer = switch pending.phase {
        case .pending: "Your account and every workspace you own are deleted on or after this date. Cancel any time before then and nothing changes."
        case .running: "The removal has started and can no longer be cancelled."
        case .other: "This deletion can't be changed here. Check its status again later."
        }
        return SettingsSection(
            "Delete account",
            footer: footer,
            dividerLeading: 16
        ) {
            SettingsRow(
                icon: "trash.fill", color: WTheme.negative,
                title: pending.phase == .running ? "Deletion in progress" : "Scheduled for deletion",
                accessory: .none
            )
            if case let .other(raw) = pending.phase {
                DeletionDetailRow(label: "Status", value: raw.capitalized)
            }
            DeletionDetailRow(label: "Requested", value: DeletionTiming.date(pending.scheduledAt),
                              spoken: DeletionTiming.spokenDate(pending.scheduledAt))
            DeletionDetailRow(label: "Deletes on or after", value: DeletionTiming.date(pending.executeAfter),
                              spoken: DeletionTiming.spokenDate(pending.executeAfter))
            TimelineView(.everyMinute) { context in
                let left = DeletionTiming.remaining(until: pending.executeAfter, now: context.date)
                DeletionDetailRow(label: "Time remaining", value: left.text, spoken: left.spoken,
                                  note: left.elapsed && !running ? "The removal runs shortly. You can still cancel until it starts." : nil)
            }
            if let reason = pending.reason {
                DeletionDetailRow(label: "Reason", value: reason)
            }
            if case .failed = load {
                staleRow
            }
            messageRows
            if pending.phase == .pending, pending.identifiable {
                SettingsButtonRow(title: "Cancel deletion", busy: busy) {
                    guard let statusOwner else { return }
                    cancelReview = CancelReview(owner: statusOwner, resourceID: shown?.resourceID, pending: pending)
                }
            } else if pending.phase == .pending {
                messageText(DeletionReviewError.unreadable.errorDescription ?? "", color: WTheme.inkSecondary)
            }
        }
    }

    private var requestSection: some View {
        SettingsSection(
            "Delete account",
            footer: expanded
                ? "Nothing is removed \(graceText), and you can cancel until then. Billing can't be changed in the app."
                : nil,
            dividerLeading: expanded ? 16 : 58
        ) {
            if !expanded {
                Button {
                    expanded = true
                    focused = true
                } label: {
                    SettingsRow(icon: "trash.fill", color: WTheme.negative, title: "Delete account", destructive: true)
                }
                .buttonStyle(MoreRowPressStyle())
            } else {
                impactRow
                SettingsFieldRow(label: "Type \(phrase) to confirm") {
                    TextField(phrase, text: $confirmation)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit { ask() }
                        .accessibilityLabel("Type \(phrase) to confirm")
                }
                SettingsFieldRow(label: "Reason (optional)") {
                    TextField("What made you leave?", text: $reason, axis: .vertical)
                        .lineLimit(1...4)
                }
                messageRows
                if unseenSchedule {
                    SettingsButtonRow(title: "Check status again", busy: busy) {
                        Task { await refresh() }
                    }
                }
                HStack(spacing: 0) {
                    SettingsButtonRow(title: "Cancel", disabled: busy) {
                        confirmation = ""
                        reason = ""
                        errorMessage = nil
                        notice = nil
                        expanded = false
                    }
                    Rectangle().fill(WTheme.hairline).frame(width: 1, height: 28)
                    SettingsButtonRow(title: "Delete account", role: .destructive, busy: busy, disabled: candidate == nil) {
                        ask()
                    }
                }
            }
        }
    }

    private var impactRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("This deletes your account and every workspace you own, with their mailboxes, campaigns, contacts and history. You lose access to workspaces other people own.")
            Text("It can't be scheduled while a workspace or agency you own has an active subscription or plan, purchased mailboxes or domain renewals, or a Warmbly Cloud connection, or while work you added to someone else's workspace is still there.")
                .foregroundStyle(WTheme.inkSecondary)
        }
        .font(.system(size: 14))
        .foregroundStyle(WTheme.ink)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var staleRow: some View {
        Label("Couldn't refresh. Showing the last status loaded.", systemImage: "wifi.exclamationmark")
            .font(.system(size: 13.5))
            .foregroundStyle(WTheme.inkSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .overlay(alignment: .trailing) {
                Button("Retry") { Task { await refresh() } }
                    .font(.system(size: 14, weight: .medium))
                    .padding(.trailing, 16)
                    .disabled(busy)
            }
    }

    @ViewBuilder
    private var messageRows: some View {
        if let errorMessage {
            messageText(errorMessage, color: WTheme.negative)
        }
        if let notice {
            messageText(notice, color: WTheme.inkSecondary)
        }
    }

    private func messageText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 13.5))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .transition(.opacity)
    }

    // MARK: Reads

    private func fetch() async -> Result<AccountDangerZone, Error> {
        do {
            let fresh: AccountDangerZone = try await env.api.get("me/danger-zone")
            return .success(fresh)
        } catch {
            return .failure(error)
        }
    }

    private func refresh() async {
        guard !busy, let owner = await env.session.rememberedDeviceOwner() else { return }
        generation += 1
        let request = generation
        if shown == nil { load = .loading }
        let result = await fetch()
        let current = await env.session.isCurrent(owner)
        guard current, request == generation else { return }
        switch result {
        case let .success(fresh):
            await accept(fresh, owner)
        case let .failure(error):
            if error is CancellationError { return }
            load = .failed(describe(error))
        }
    }

    /// Applies a read for `owner`, and settles an unresolved write by what the server now holds.
    private func accept(_ fresh: AccountDangerZone, _ owner: Owner) async {
        guard DeletionRequest.sameResource(fresh.resourceID, owner.userID) else {
            load = .failed("The status returned was for a different account, so it isn't shown.")
            return
        }
        let settling = unresolved
        status = fresh
        statusOwner = owner
        load = .loaded
        unresolved = nil
        switch settling {
        case .schedule?:
            if fresh.pendingDeletion != nil {
                await didSchedule(owner)
                notice = "Your account is scheduled for deletion."
            } else {
                // Unproven either way: the POST may still land, so nothing is resent and the entries stay.
                unseenSchedule = true
                errorMessage = DeletionReviewError.notScheduled.errorDescription
            }
        case let .cancel(sent)?:
            if let now = fresh.pendingDeletion {
                errorMessage = now.isSame(as: sent)
                    ? DeletionReviewError.stillScheduled.errorDescription
                    : DeletionReviewError.changed.errorDescription
            } else {
                await announce(owner)
                if sent.pastDeadline() {
                    notice = DeletionReviewError.notPendingPastDeadline.errorDescription
                } else {
                    notice = "Deletion cancelled. Your account stays as it is."
                }
            }
        case nil:
            if unseenSchedule {
                unseenSchedule = false
                if fresh.pendingDeletion != nil {
                    await didSchedule(owner)
                    errorMessage = nil
                    notice = "Your account is scheduled for deletion."
                } else {
                    errorMessage = nil
                    notice = "Still no pending deletion is showing. If you still want it, you can schedule it again."
                }
            }
        }
    }

    private func reset() {
        generation += 1
        status = nil
        statusOwner = nil
        load = .loading
        unresolved = nil
        expanded = false
        confirmation = ""
        reason = ""
        review = nil
        reauthReview = nil
        showReauth = false
        cancelReview = nil
        errorMessage = nil
        notice = nil
        unseenSchedule = false
    }

    // MARK: Schedule

    private func ask() {
        guard !busy, let candidate else { return }
        errorMessage = nil
        notice = nil
        review = candidate
    }

    /// Runs only what was reviewed, if the form and account still describe it.
    private func confirmSchedule(_ asked: Review) {
        review = nil
        guard asked == candidate else {
            errorMessage = DeletionReviewError.changed.errorDescription
            return
        }
        Task { await submit(asked) }
    }

    private func submit(_ asked: Review) async {
        guard !busy, unresolved == nil else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        notice = nil
        // Sending again is the member's own choice; the read below still settles anything that landed meanwhile.
        unseenSchedule = false
        generation += 1
        guard await env.session.isCurrent(asked.owner) else {
            errorMessage = WorkspaceAsk<Void>.outdated
            return
        }
        // Latest status first: nothing is sent on a failed read or a changed account.
        let latest = await fetch()
        guard await env.session.isCurrent(asked.owner) else { return }
        switch latest {
        case let .failure(error):
            if !(error is CancellationError) { load = .failed(describe(error)) }
            errorMessage = DeletionReviewError.statusUnread.errorDescription
            return
        case let .success(fresh):
            await accept(fresh, asked.owner)
            guard load == .loaded else { return }
            if fresh.pendingDeletion != nil {
                notice = "Your account is already scheduled for deletion."
                clearForm()
                return
            }
            let freshPhrase = DeletionRequest.nonEmpty(fresh.confirmationHint) ?? asked.phrase
            guard DeletionRequest.sameResource(fresh.resourceID, asked.resourceID),
                  freshPhrase.lowercased() == asked.phrase.lowercased(), fresh.graceDays == asked.graceDays,
                  DeletionRequest.matches(asked.typed, freshPhrase) else {
                errorMessage = DeletionReviewError.changed.errorDescription
                return
            }
        }
        let request = ScheduleAccountDeletionBody(confirmation: asked.typed, reason: asked.reason.isEmpty ? nil : asked.reason)
        do {
            let created: PendingAccountDeletion = try await env.api.post("me/danger-zone/delete", body: request)
            guard await env.session.isCurrent(asked.owner) else { return }
            generation += 1
            var next = status ?? AccountDangerZone()
            next.pendingDeletion = created
            status = next
            statusOwner = asked.owner
            load = .loaded
            await didSchedule(asked.owner)
            notice = "Your account is scheduled for deletion."
        } catch let error as APIError where error.code == "reauth_required" {
            guard await env.session.isCurrent(asked.owner) else { return }
            reauthReview = asked
            showReauth = true
            return
        } catch let error where DeletionRequest.isUncertain(error) {
            unresolved = .schedule
            await reconcile(asked.owner)
            return
        } catch {
            guard await env.session.isCurrent(asked.owner) else { return }
            // A refusal keeps what was typed; a conflict means the status moved, so it is read again.
            errorMessage = describe(error)
            if case let .server(code, _)? = error as? APIError, code == 409 { await reread(asked.owner) }
            return
        }
        await reread(asked.owner)
    }

    /// Cleanup for a deletion now pending: only for the account, sign-in and server that asked.
    private func didSchedule(_ owner: Owner) async {
        clearForm()
        await env.session.forgetRememberedDevice(for: owner)
        await announce(owner)
    }

    private func clearForm() {
        confirmation = ""
        reason = ""
        expanded = false
    }

    // MARK: Cancel

    private func confirmCancel(_ asked: CancelReview) {
        cancelReview = nil
        guard asked.owner.userID == userID, asked.owner == statusOwner,
              DeletionRequest.sameResource(shown?.resourceID, asked.resourceID),
              shown?.pendingDeletion?.isSame(as: asked.pending) == true else {
            errorMessage = DeletionReviewError.changed.errorDescription
            return
        }
        Task { await cancel(asked) }
    }

    private func cancel(_ asked: CancelReview) async {
        guard !busy, unresolved == nil else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        notice = nil
        generation += 1
        guard await env.session.isCurrent(asked.owner) else {
            errorMessage = WorkspaceAsk<Void>.outdated
            return
        }
        // Only the deletion that was reviewed is cancelled.
        let latest = await fetch()
        guard await env.session.isCurrent(asked.owner) else { return }
        switch latest {
        case let .failure(error):
            if !(error is CancellationError) { load = .failed(describe(error)) }
            errorMessage = DeletionReviewError.statusUnread.errorDescription
            return
        case let .success(fresh):
            await accept(fresh, asked.owner)
            guard load == .loaded else { return }
            guard let now = fresh.pendingDeletion else {
                notice = asked.pending.pastDeadline()
                    ? DeletionReviewError.notPendingPastDeadline.errorDescription
                    : DeletionReviewError.noLongerPending.errorDescription
                await announce(asked.owner)
                return
            }
            // The exact record reviewed: its id, or for an older payload every date, never a replacement.
            guard now.phase == .pending, DeletionRequest.sameResource(fresh.resourceID, asked.resourceID),
                  now.isSame(as: asked.pending) else {
                errorMessage = DeletionReviewError.changed.errorDescription
                return
            }
        }
        do {
            let _: EmptyBody = try await env.api.delete("me/danger-zone/delete")
            guard await env.session.isCurrent(asked.owner) else { return }
            generation += 1
            status?.pendingDeletion = nil
            notice = asked.pending.pastDeadline()
                ? DeletionReviewError.notPendingPastDeadline.errorDescription
                : "Deletion cancelled. Your account stays as it is."
            await announce(asked.owner)
        } catch let error where DeletionRequest.isUncertain(error) {
            unresolved = .cancel(asked.pending)
            await reconcile(asked.owner)
            return
        } catch {
            guard await env.session.isCurrent(asked.owner) else { return }
            errorMessage = describe(error)
        }
        await reread(asked.owner)
    }

    // MARK: Reconcile

    /// Reads the status after an unknown answer; until a read lands, nothing more can be sent.
    private func reconcile(_ owner: Owner) async {
        generation += 1
        let request = generation
        let result = await fetch()
        guard await env.session.isCurrent(owner), request == generation else { return }
        switch result {
        case let .success(fresh):
            await accept(fresh, owner)
        case let .failure(error):
            load = .failed(error is CancellationError ? "The status wasn't read." : describe(error))
            errorMessage = DeletionReviewError.unresolved.errorDescription
        }
    }

    /// A follow-up read after a write; a failure here keeps what is shown and offers a retry.
    private func reread(_ owner: Owner) async {
        generation += 1
        let request = generation
        let result = await fetch()
        guard await env.session.isCurrent(owner), request == generation else { return }
        switch result {
        case let .success(fresh): await accept(fresh, owner)
        case let .failure(error): if !(error is CancellationError) { load = .failed(describe(error)) }
        }
    }

    private func describe(_ error: Error) -> String {
        (error as? APIError)?.errorDescription ?? error.localizedDescription
    }

    /// Lets the workspace status banner read the pending deletion again, for the same account only.
    private func announce(_ owner: Owner) async {
        guard await env.session.isCurrent(owner) else { return }
        NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
    }
}

/// A label and its value in a settings card, stacking when the text is large.
struct DeletionDetailRow: View {
    let label: String
    let value: String
    var spoken: String?
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    labelText
                    Spacer(minLength: 8)
                    valueText.multilineTextAlignment(.trailing)
                }
                VStack(alignment: .leading, spacing: 2) {
                    labelText
                    valueText
                }
            }
            if let note {
                Text(note)
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue([spoken ?? value, note].compactMap { $0 }.joined(separator: ". "))
    }

    private var labelText: some View {
        Text(label).font(.system(size: 15)).foregroundStyle(WTheme.inkSecondary)
    }

    private var valueText: some View {
        Text(value)
            .font(.system(size: 15, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(WTheme.ink)
            .fixedSize(horizontal: false, vertical: true)
    }
}

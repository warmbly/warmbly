import Foundation
import SwiftUI

// Reviewed vendor reconnect of named Google mailboxes (`POST /emails/vendors/:id/reconnect`), sent in server batches one at a time.

/// The healthy vendor accounts the migration list names, each with its mailboxes across every domain.
struct VendorReconnectCandidate: Identifiable, Equatable {
    struct Box: Identifiable, Equatable, Hashable {
        var id: String
        var email: String
        var domain: String
    }

    let id: String
    var vendor: String
    var boxes: [Box]

    var domains: [String] { Array(Set(boxes.map(\.domain))).sorted() }

    /// One entry per connection, in the order the list first names it; a mailbox listed twice counts once.
    static func from(_ groups: [SigninMigrationGroup]) -> [VendorReconnectCandidate] {
        var order: [String] = []
        var byID: [String: VendorReconnectCandidate] = [:]
        var seen: Set<String> = []
        for group in groups {
            for box in group.mailboxes {
                guard let connection = box.vendorConnectionID, !connection.isEmpty, seen.insert(box.id).inserted else { continue }
                if byID[connection] == nil {
                    order.append(connection)
                    byID[connection] = VendorReconnectCandidate(id: connection, vendor: box.vendor ?? "", boxes: [])
                }
                byID[connection]?.boxes.append(Box(id: box.id, email: box.email, domain: group.domain))
            }
        }
        return order.compactMap { byID[$0] }
    }
}

/// Who, where and with what authority a reconnect was confirmed; nothing it sends goes out under anything else.
struct VendorReconnectScope: Equatable {
    var owner: WorkspaceOwner
    var origin: String
    var identity: Int
    var connectionID: String
    /// The server, preview sign-in, member, workspace and permissions reviewed, as `shell(_:)` reads them.
    var shell: String

    /// The same stamp the migration screen's reads are scoped by; any change to role or access changes it.
    @MainActor static func shell(_ session: SessionStore) -> String {
        APIClient.originKey() + "|" + String(session.clientPreviewSignIn) + "|" + session.shellIdentity
    }
}

/// One reconnect: the reviewed mailboxes for one vendor account, in batches the server takes.
@MainActor @Observable
final class VendorReconnectRun {
    /// The server's limit on one request (`maxReconnectMailboxes`).
    static let batchSize = 1000

    enum BatchState: Equatable {
        /// Not sent yet.
        case waiting
        case sending
        /// The server answered: its rows for this batch's mailboxes, by status.
        case answered(VendorReconnectTally)
        /// A definite refusal; nothing in this batch started.
        case refused(String)
        /// No clear answer. Sending the same bytes with the same key asks for the first answer.
        case unsettled
        /// The server lost the answer or the key lapsed; check each mailbox before anything new.
        case unknown(String)

        var settled: Bool {
            switch self {
            case .answered, .refused, .unknown: true
            case .waiting, .sending, .unsettled: false
            }
        }
    }

    struct Batch: Identifiable, Equatable {
        let id: Int
        let ids: [String]
        let intent: MailboxImportIntent
        /// When it first went out; its key protects a resend only within `SendAttempt.keyLifetime` of this.
        var firstTried: Date?
        var state = BatchState.waiting
    }

    let scope: VendorReconnectScope
    let vendor: String
    /// The reviewed selection, deduplicated and sorted, exactly as the batches carry it.
    let selection: [String]
    private(set) var batches: [Batch]
    private(set) var running = false
    /// Set by Stop and kept until the member resumes by hand, so a retry after a fresh sign-in sends nothing new either.
    private(set) var stopRequested = false

    init?(scope: VendorReconnectScope, vendor: String, ids: some Sequence<String>) {
        let unique = Array(Set(ids.filter { !$0.isEmpty })).sorted()
        // An empty or omitted list reconnects every mailbox on the account, so it is never built here.
        guard !unique.isEmpty else { return nil }
        var built: [Batch] = []
        var start = 0
        while start < unique.count {
            let slice = Array(unique[start..<min(start + Self.batchSize, unique.count)])
            guard let intent = MailboxImportIntent.confirm("emails/vendors/\(scope.connectionID)/reconnect",
                                                           VendorReconnectBody(emailAccountIDs: slice),
                                                           owner: scope.owner, pending: nil) else { return nil }
            built.append(Batch(id: built.count, ids: slice, intent: intent))
            start += Self.batchSize
        }
        self.scope = scope
        self.vendor = vendor
        selection = unique
        batches = built
    }

    var total: Tally { batches.reduce(into: Tally()) { $0.add($1) } }
    var finished: Bool { batches.allSatisfy(\.state.settled) }
    /// The first batch still to send or settle.
    var next: Batch? { batches.first { !$0.state.settled } }
    var blockedByUnknown: Bool { batches.contains { if case .unknown = $0.state { true } else { false } } }

    /// Whether resending the waiting batch's key can still return its first answer.
    private func keyAlive(_ batch: Batch) -> Bool {
        guard let first = batch.firstTried else { return true }
        return SendAttempt.keyIsLive(since: first)
    }

    /// Mailboxes in batches with no answer and no unclear send, which may still be narrowed before they go out.
    var waitingIDs: Set<String> { Set(batches.filter { $0.state == .waiting }.flatMap(\.ids)) }

    /// Keeps only `listed` in waiting batches (re-keyed); sent or unclear batches keep body and key. Returns how many were left out.
    @discardableResult
    func narrowWaiting(to listed: Set<String>) -> Int {
        guard !running else { return 0 }
        var dropped = 0
        var kept: [Batch] = []
        for batch in batches {
            guard batch.state == .waiting else {
                kept.append(batch)
                continue
            }
            let ids = batch.ids.filter { listed.contains($0) }
            dropped += batch.ids.count - ids.count
            if ids.count == batch.ids.count {
                kept.append(batch)
            } else if !ids.isEmpty {
                if let intent = MailboxImportIntent.confirm("emails/vendors/\(scope.connectionID)/reconnect",
                                                            VendorReconnectBody(emailAccountIDs: ids), owner: scope.owner, pending: nil) {
                    kept.append(Batch(id: batch.id, ids: ids, intent: intent))
                } else {
                    kept.append(Batch(id: batch.id, ids: ids, intent: batch.intent, state: .refused("This batch couldn't be prepared again, so nothing in it was sent.")))
                }
            }
        }
        // Numbered again so progress reads "batch n of m" without gaps.
        batches = kept.enumerated().map { index, batch in
            Batch(id: index, ids: batch.ids, intent: batch.intent, firstTried: batch.firstTried, state: batch.state)
        }
        supersedeInspection()
        return dropped
    }

    private static func shellMatches(_ scope: VendorReconnectScope, _ session: SessionStore) -> Bool {
        VendorReconnectScope.shell(session) == scope.shell
    }

    func requestStop() { if running { stopRequested = true } }

    /// Stopped by the member with batches still to send; only a manual resume clears it.
    var stopped: Bool { stopRequested && !running && !finished }

    /// Whether the member, sign-in, server, workspace and role are still the ones this reconnect was confirmed under.
    private func inScope(_ session: SessionStore, identity: Int) -> Bool {
        session.workspaceOwner == scope.owner && session.canAct(.manageEmails)
            && APIClient.originKey() == scope.origin && identity == scope.identity && Self.shellMatches(scope, session)
    }

    /// What the vendor account's current reconnect holds for each batch without a definite answer; a read only, it changes no batch.
    private(set) var inspected: [Int: VendorReconnectTally] = [:]
    private(set) var inspecting = false
    private(set) var inspectIssue: String?
    /// Bumped by every read and every send; a read that lands after either changes nothing.
    private var generation = 0

    /// Reads `GET /emails/vendors/:id/reconnect` under the confirmed scope. Rows may be from an earlier reconnect, so nothing is marked started from them.
    func inspect(api: APIClient, session: SessionStore) async {
        guard !inspecting, !running else { return }
        generation += 1
        let mine = generation
        inspecting = true
        defer { if generation == mine { inspecting = false } }
        let identity = await api.identity
        guard generation == mine else { return }
        guard inScope(session, identity: identity) else {
            inspected = [:]
            inspectIssue = "Your sign-in, server, workspace or role changed, so nothing was read."
            return
        }
        // Only batches still unclear when the read went out, so an answer that lands later can't relabel a settled one.
        let asked = batches.filter { if case .unsettled = $0.state { true } else if case .unknown = $0.state { true } else { false } }
        do {
            let path = "emails/vendors/\(scope.connectionID)/reconnect"
            let answer: VendorReconnectAnswer = try await WorkspaceContext.$identity.withValue(scope.identity) {
                try await WorkspaceContext.$owner.withValue(scope.owner) { try await api.get(path) }
            }
            let now = await api.identity
            guard generation == mine, !Task.isCancelled else { return }
            guard inScope(session, identity: now) else {
                inspected = [:]
                inspectIssue = "Your sign-in, server, workspace or role changed while reading, so the answer was set aside."
                return
            }
            var found: [Int: VendorReconnectTally] = [:]
            for batch in asked where batches.first(where: { $0.id == batch.id })?.state == batch.state {
                found[batch.id] = VendorReconnectTally(answer.data, asked: batch.ids)
            }
            inspected = found
            inspectIssue = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == mine else { return }
            inspectIssue = error.localizedDescription
        }
    }

    /// Sets aside any read in flight and what earlier reads found: a send changes what they describe.
    private func supersedeInspection() {
        generation += 1
        inspecting = false
        inspected = [:]
        inspectIssue = nil
    }

    /// Sends open batches one at a time through `action` so a fresh sign-in resumes with the same key; stops at the first unclear answer.
    func run(api: APIClient, session: SessionStore, action: WorkspaceAction, onProgress: @escaping @MainActor () -> Void) {
        guard !running, !inspecting, !action.busy, !finished, !blockedByUnknown else { return }
        // Only this manual resume clears Stop; the retry after a fresh sign-in re-enters below and keeps it.
        stopRequested = false
        action.run({ [weak self] in
            guard let self, !self.running else { return }
            self.running = true
            self.supersedeInspection()
            defer { self.running = false }
            while !Task.isCancelled, !self.stopRequested, let batch = self.next {
                // Checked before every write, including the resend after a fresh sign-in.
                let identity = await api.identity
                guard self.inScope(session, identity: identity) else {
                    throw WorkspaceIssue("Your sign-in, server, workspace or role changed, so nothing more was sent. Review the mailboxes again here.")
                }
                // Stop pressed while the sign-in was read still holds before anything goes out.
                guard !self.stopRequested, !Task.isCancelled,
                      let index = self.batches.firstIndex(where: { $0.id == batch.id }),
                      self.batches[index].state == batch.state else { return }
                guard !batch.ids.isEmpty else {
                    self.batches[index].state = .refused("Nothing to send in this batch.")
                    continue
                }
                guard self.keyAlive(batch) else {
                    self.batches[index].state = .unknown("Too long has passed to ask the server about this batch again. Check these mailboxes before reconnecting them.")
                    onProgress()
                    return
                }
                let wasOpen = batch.state == .unsettled
                if self.batches[index].firstTried == nil { self.batches[index].firstTried = Date() }
                self.batches[index].state = .sending
                do {
                    let answer: VendorReconnectAnswer = try await batch.intent.sendDecoding(api)
                    self.batches[index].state = .answered(VendorReconnectTally(answer.data, asked: batch.ids))
                    onProgress()
                } catch let error as APIError where error.code == "reauth_required" {
                    // Refused before it ran; the retry after signing in sends this same batch with its key, unless Stop was pressed.
                    self.batches[index].state = wasOpen ? .unsettled : .waiting
                    onProgress()
                    if self.stopRequested { return }
                    throw error
                } catch {
                    if MailboxImportIntent.outcomeLost(error) {
                        self.batches[index].state = .unknown("The server couldn't say whether \(self.vendor) started this batch. Check these mailboxes before reconnecting them.")
                        onProgress()
                        return
                    }
                    if MailboxImportIntent.unsettled(error) || error is CancellationError || error is RequestScopeError {
                        self.batches[index].state = .unsettled
                        onProgress()
                        if let scopeError = error as? RequestScopeError { throw scopeError }
                        return
                    }
                    if error.apiCode == "mailbox_vendor_reconnect_none", case .server(404, _)? = error as? APIError {
                        // None of these is still a Google mailbox on this account: definite, and nothing started, so the rest can go on.
                        self.batches[index].state = .answered(VendorReconnectTally([], asked: batch.ids))
                        onProgress()
                        continue
                    }
                    self.batches[index].state = .refused(error.localizedDescription)
                    onProgress()
                    throw error
                }
            }
        }, in: scope.owner.orgID)
    }

    /// Rows and statuses summed over the batches that answered.
    struct Tally {
        var answered = VendorReconnectTally([], asked: [])
        var batchesAnswered = 0
        var batchesRefused = 0
        var batchesOpen = 0
        var batchesUnknown = 0
        /// Mailboxes in batches with no definite answer.
        var mailboxesUnclear = 0

        mutating func add(_ batch: Batch) {
            switch batch.state {
            case let .answered(tally):
                answered.merge(tally)
                batchesAnswered += 1
            case .refused:
                batchesRefused += 1
            case .unknown:
                batchesUnknown += 1
                mailboxesUnclear += batch.ids.count
            case .unsettled, .sending:
                batchesOpen += 1
                mailboxesUnclear += batch.ids.count
            case .waiting:
                break
            }
        }
    }
}

/// `POST /emails/vendors/:id/reconnect` answer: one row per mailbox in the job that the request named.
struct VendorReconnectAnswer: Decodable {
    struct Row: Decodable {
        var emailAccountID: String?
        var email: String?
        var status: String?
        enum CodingKeys: String, CodingKey {
            case email, status
            case emailAccountID = "email_account_id"
        }
    }

    var data: [Row]
}

/// Counts only rows for mailboxes the batch asked for; what was asked and left out the server refused to take.
struct VendorReconnectTally: Equatable {
    /// Queued, trusting or signing in: started now or already under way at the vendor.
    var inProgress = 0
    var connected = 0
    var failed = 0
    /// A status this build doesn't know; shown as it is, never counted as done.
    var other = 0
    /// Asked for, but not in the answer: no longer a Google mailbox on this vendor account.
    var notTaken = 0

    init(_ rows: [VendorReconnectAnswer.Row], asked: [String]) {
        let wanted = Set(asked)
        var matched: Set<String> = []
        for row in rows {
            guard let id = row.emailAccountID?.lowercased(),
                  let match = wanted.first(where: { $0.lowercased() == id }), matched.insert(match).inserted else { continue }
            switch row.status ?? "" {
            case "queued", "trusting", "signing_in": inProgress += 1
            case "connected": connected += 1
            case "failed": failed += 1
            default: other += 1
            }
        }
        notTaken = wanted.count - matched.count
    }

    mutating func merge(_ other: VendorReconnectTally) {
        inProgress += other.inProgress
        connected += other.connected
        failed += other.failed
        self.other += other.other
        notTaken += other.notTaken
    }

    /// The same counts without the mailboxes the answer left out.
    var listedOnly: VendorReconnectTally {
        var copy = self
        copy.notTaken = 0
        return copy
    }

    /// Plain-language parts, leaving out zeros.
    func parts(_ vendor: String) -> [String] {
        var out: [String] = []
        if inProgress > 0 { out.append("\(MailboxSourceText.mailboxes(inProgress)) signing in again through \(vendor)") }
        if connected > 0 { out.append("\(connected) already reconnected") }
        if failed > 0 { out.append("\(failed) couldn't start") }
        if other > 0 { out.append("\(other) in a state Warmbly doesn't recognize") }
        if notTaken > 0 { out.append("\(notTaken) not taken (no longer a Google mailbox on this vendor account)") }
        return out
    }
}

private extension Error {
    var apiCode: String? { (self as? APIError)?.code }
}

// MARK: - Review

/// Choose which of a vendor account's listed mailboxes to reconnect, across its domains, before anything is sent.
struct VendorReconnectReviewSheet: View {
    let candidate: VendorReconnectCandidate
    let vendorName: String
    @Binding var picked: Set<String>
    let confirm: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var asking = false

    private var chosen: Int { candidate.boxes.filter { picked.contains($0.id) }.count }
    private var batches: Int { (chosen + VendorReconnectRun.batchSize - 1) / VendorReconnectRun.batchSize }

    private func visible(_ domain: String) -> [VendorReconnectCandidate.Box] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate.boxes.filter { $0.domain == domain && (term.isEmpty || $0.email.localizedCaseInsensitiveContains(term)) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    let all = candidate.boxes.map(\.id)
                    let everything = all.allSatisfy(picked.contains)
                    Button(everything ? "Clear every mailbox" : "Pick all \(all.count) across \(domainCount(candidate.domains.count))") {
                        if everything { picked.subtract(all) } else { picked.formUnion(all) }
                    }
                    .frame(minHeight: 44)
                } footer: {
                    Text("\(vendorName) signs in again as each picked mailbox. Each renews in place and keeps its history.")
                }
                ForEach(candidate.domains, id: \.self) { domain in
                    let rows = visible(domain)
                    if !rows.isEmpty {
                        Section {
                            let ids = candidate.boxes.filter { $0.domain == domain }.map(\.id)
                            let full = ids.allSatisfy(picked.contains)
                            Button(full ? "Clear \(domain)" : "Pick all on \(domain) (\(ids.count))") {
                                if full { picked.subtract(ids) } else { picked.formUnion(ids) }
                            }
                            .frame(minHeight: 44)
                            ForEach(rows) { box in row(box) }
                        } header: {
                            Text("\(domain) · \(candidate.boxes.filter { $0.domain == domain && picked.contains($0.id) }.count) of \(candidate.boxes.filter { $0.domain == domain }.count)")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $search, prompt: "Search mailboxes")
            .navigationTitle("Reconnect through \(vendorName)")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                Text(chosen == 0 ? "Pick at least one mailbox."
                     : batches > 1 ? "\(MailboxSourceText.mailboxes(chosen)) picked, sent in \(batches) batches of up to \(VendorReconnectRun.batchSize.formatted())."
                     : "\(MailboxSourceText.mailboxes(chosen)) picked.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    .frame(maxWidth: .infinity).padding(10).background(.bar)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Reconnect") { asking = true }.disabled(chosen == 0)
                }
            }
            .confirmationDialog("Reconnect \(MailboxSourceText.mailboxes(chosen)) through \(vendorName)?", isPresented: $asking, titleVisibility: .visible) {
                Button("Reconnect") {
                    dismiss()
                    confirm()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only the mailboxes you picked are sent\(batches > 1 ? ", one batch at a time" : ""). Nothing is bought and nothing is removed.")
            }
        }
    }

    private func domainCount(_ n: Int) -> String { n == 1 ? "1 domain" : "\(n) domains" }

    private func row(_ box: VendorReconnectCandidate.Box) -> some View {
        let on = picked.contains(box.id)
        return Button {
            if on { picked.remove(box.id) } else { picked.insert(box.id) }
        } label: {
            HStack {
                Text(box.email).foregroundStyle(WTheme.ink).lineLimit(1)
                Spacer()
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(on ? WTheme.accentDeep : WTheme.inkTertiary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Where a reconnect stands: progress, what each answered batch said, and the next step it allows.
struct VendorReconnectRunStatus: View {
    let run: VendorReconnectRun
    let vendorName: String
    let busy: Bool
    let resume: () -> Void
    let inspect: () -> Void
    let discard: () -> Void

    var body: some View {
        let tally = run.total
        let sent = tally.batchesAnswered + tally.batchesRefused
        VStack(alignment: .leading, spacing: 6) {
            if run.batches.count > 1 {
                ProgressView(value: Double(sent), total: Double(run.batches.count)) {
                    Text("\(sent) of \(run.batches.count) batches answered").font(.footnote)
                }
            }
            let parts = tally.answered.parts(vendorName)
            if !parts.isEmpty {
                Text(parts.joined(separator: "; ") + ".").font(.footnote).foregroundStyle(WTheme.ink)
            }
            if tally.batchesRefused > 0 {
                ForEach(run.batches.filter { if case .refused = $0.state { true } else { false } }) { batch in
                    if case let .refused(message) = batch.state {
                        Text("Batch \(batch.id + 1) wasn't started: \(message)").font(.footnote).foregroundStyle(WTheme.negative)
                    }
                }
            }
            if tally.batchesOpen > 0, !run.running {
                Text("Warmbly couldn't confirm \(MailboxSourceText.mailboxes(tally.mailboxesUnclear)) started. Check what the server has, or send the same batch again; it repeats the same request, so it isn't started twice while the server still has the first answer.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
            if run.stopped {
                Text("Stopped. Nothing more is sent until you continue.").font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            if tally.batchesUnknown > 0 {
                ForEach(run.batches.filter { if case .unknown = $0.state { true } else { false } }) { batch in
                    if case let .unknown(message) = batch.state {
                        Text(message).font(.footnote).foregroundStyle(WTheme.warning)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
        ForEach(run.batches.filter { run.inspected[$0.id] != nil }) { batch in
            if let seen = run.inspected[batch.id] {
                let listed = seen.inProgress + seen.connected + seen.failed + seen.other
                Text(listed == 0
                     ? "Batch \(batch.id + 1): none of its \(MailboxSourceText.mailboxes(batch.ids.count)) is in \(vendorName)'s current reconnect."
                     : "Batch \(batch.id + 1): \(listed) of \(batch.ids.count) are in \(vendorName)'s current reconnect (" + seen.listedOnly.parts(vendorName).joined(separator: "; ") + "). Some may be from an earlier reconnect.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        }
        if let issue = run.inspectIssue {
            Text("Couldn't read the vendor's reconnect: \(issue)").font(.footnote).foregroundStyle(WTheme.negative)
        }
        if run.inspecting {
            HStack { ProgressView(); Text("Reading what the server has…").font(.footnote).foregroundStyle(WTheme.inkSecondary) }
        }
        if run.running {
            HStack {
                ProgressView()
                Text(run.stopRequested ? "Stopping after this batch…" : "Sending batch \((run.next?.id ?? 0) + 1) of \(run.batches.count)…")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            if run.batches.count > 1, !run.stopRequested {
                Button("Stop after this batch", systemImage: "stop.circle") { run.requestStop() }
                    .frame(minHeight: 44)
            }
        } else {
            if !run.finished, !run.blockedByUnknown {
                let open = run.total.batchesOpen > 0
                Button(open ? "Send the same batch again" : "Send the remaining batches", systemImage: "arrow.clockwise") { resume() }
                    .frame(minHeight: 44)
                    .disabled(busy || run.inspecting)
            }
            if run.total.batchesOpen > 0 || run.total.batchesUnknown > 0 {
                Button("Check what the server has", systemImage: "magnifyingglass") { inspect() }
                    .frame(minHeight: 44)
                    .disabled(busy || run.inspecting)
            }
            Button(run.finished ? "Done" : "Forget this reconnect", systemImage: run.finished ? "checkmark" : "xmark") { discard() }
                .frame(minHeight: 44)
                .disabled(busy)
        }
    }
}

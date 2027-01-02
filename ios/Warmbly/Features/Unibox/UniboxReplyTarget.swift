import SwiftUI

// MARK: - Sender directory

/// Reply-from mailboxes: `GET /emails` pages when allowed, else the inbox overview, keeping the reply on the holding mailbox.
@MainActor
@Observable
final class UniboxSenderDirectory {
    /// Every mailbox read so far (list pages, searches and exact checks), in the order first seen.
    private(set) var accounts: [EmailAccount] = []
    /// The list was read to its last page, so a mailbox missing from it is gone.
    private(set) var complete = false
    /// The list has pages after the ones read; `loadMore` reads the next one.
    private(set) var canLoadMore = false
    /// The member reads the mailbox directory; off, nothing but the holding mailbox is offered.
    private(set) var readable = false
    /// Listing mailboxes isn't permitted (as opposed to a failed read): only the holding mailbox can send.
    private(set) var holderOnly = false
    /// Mailboxes an exact read found gone or out of the member's reach.
    private(set) var gone: Set<String> = []
    /// The inbox overview's mailboxes: id and address of each mailbox the member reads mail in.
    private(set) var overviewMailboxes: [UniboxMailboxCount] = []
    /// Scheduled sends waiting and the workspace's cap, from the overview.
    private(set) var scheduledPending: Int?
    private(set) var scheduledMax: Int?
    private(set) var isLoading = false
    private(set) var loadError: String?
    /// A server search for a mailbox the loaded pages do not reach.
    private(set) var searchResults: [EmailAccount]?
    private(set) var isSearching = false
    private(set) var scope: UniboxActionScope?
    private var loadedAt: Date?
    private var nextCursor: String?
    /// Every cursor followed since the list was last read from the top, so paging never loops back.
    private var seenCursors: Set<String> = []
    /// Bumped by every read that replaces the list, so an older read landing late changes nothing.
    private var generation = 0
    private var searchGeneration = 0

    /// Pages read on open; the rest only on request, so opening a reply never reads the whole fleet.
    private static let pageSize = 200
    private static let initialPages = 2

    func account(_ id: String?) -> EmailAccount? {
        guard let id else { return nil }
        return accounts.first { $0.id == id }
    }

    /// The address a mailbox sends as, from the directory or the overview.
    func address(of id: String?) -> String? {
        guard let id else { return nil }
        if let account = account(id) { return Self.sendingAddress(account) }
        return overviewMailboxes.first { $0.id == id }?.email
    }

    nonisolated static func sendingAddress(_ account: EmailAccount) -> String {
        account.sendAsEmail.flatMap { $0.isEmpty ? nil : $0 } ?? account.email
    }

    /// Every address the workspace's readable mailboxes own, lowercased: their addresses and send-as aliases.
    var ownAddresses: Set<String> {
        var own = Set(accounts.flatMap { [$0.email, $0.sendAsEmail ?? ""] })
        own.formUnion(overviewMailboxes.compactMap(\.email))
        return Set(own.map { UniboxAddress.bare($0).lowercased() }.filter { !$0.isEmpty })
    }

    /// Whether a scheduled send would be refused for a full queue.
    var atScheduleCap: Bool {
        guard let max = scheduledMax, max > 0, let pending = scheduledPending else { return false }
        return pending >= max
    }

    /// Reads overview and first directory pages once per scope; `force` reads again anyway and only the newest read is kept.
    func ensureLoaded(_ api: APIClient, scope: UniboxActionScope, canReadDirectory: Bool, force: Bool = false) async {
        if scope != self.scope {
            self.scope = scope
            reset()
        } else if loadedAt != nil, !force {
            return
        } else if isLoading, !force {
            return
        }
        generation += 1
        let mine = generation
        isLoading = true
        defer { if scope == self.scope, mine == generation { isLoading = false } }

        do {
            let overview: UniboxOverview = try await scope.run { try await api.get("unibox/overview") }
            guard scope == self.scope, mine == generation else { return }
            overviewMailboxes = overview.mailboxes ?? []
            scheduledPending = overview.scheduledPending
            scheduledMax = overview.scheduledPendingMax
        } catch let APIError.server(status, _) where status == 403 {
            guard scope == self.scope, mine == generation else { return }
            // Inbox access is gone: nothing read before is offered any more.
            overviewMailboxes = []
            scheduledPending = nil
            scheduledMax = nil
        } catch {
            // The overview only names mailboxes and the queue; a failure keeps what it said before.
        }
        guard canReadDirectory else {
            guard scope == self.scope, mine == generation else { return }
            dropDirectory()
            loadedAt = .now
            return
        }
        var read: [EmailAccount] = []
        var cursor: String?
        var more = false
        var cyclic = false
        var followed: Set<String> = []
        do {
            for _ in 0 ..< Self.initialPages {
                let page = try await page(api, scope: scope, cursor: cursor)
                guard scope == self.scope, mine == generation else { return }
                read += page.data
                guard page.pagination?.hasMore == true else { more = false; break }
                guard let next = page.pagination?.nextCursor, !next.isEmpty, followed.insert(next).inserted, next != cursor else {
                    // A server saying "more" without a new cursor cannot be continued: the list stays partial.
                    cyclic = true
                    more = false
                    break
                }
                cursor = next
                more = true
            }
            complete = !more && !cyclic
            replaceList(read, keepExtras: !complete)
            nextCursor = more ? cursor : nil
            seenCursors = followed
            canLoadMore = more
            readable = true
            holderOnly = false
            loadError = cyclic ? "The mailbox list didn't page as expected, so a mailbox may be missing." : nil
            loadedAt = .now
        } catch let APIError.server(status, _) where status == 403 {
            guard scope == self.scope, mine == generation else { return }
            dropDirectory()
            loadedAt = .now
        } catch {
            guard scope == self.scope, mine == generation else { return }
            // What loaded before stays, marked partial; a member keeps the holding mailbox either way.
            complete = false
            loadError = error.localizedDescription
        }
    }

    /// Reads the next page of the directory, for a mailbox past the ones loaded.
    func loadMore(_ api: APIClient) async {
        guard let scope, readable, canLoadMore, let cursor = nextCursor, !isLoading else { return }
        let mine = generation
        isLoading = true
        defer { if scope == self.scope, mine == generation { isLoading = false } }
        do {
            let page = try await page(api, scope: scope, cursor: cursor)
            guard scope == self.scope, mine == generation else { return }
            merge(page.data)
            if page.pagination?.hasMore == true, let next = page.pagination?.nextCursor, !next.isEmpty, next != cursor,
               seenCursors.insert(next).inserted {
                nextCursor = next
                canLoadMore = true
            } else {
                // A repeated cursor ends paging but never proves the list complete.
                let cyclic = page.pagination?.hasMore == true
                nextCursor = nil
                canLoadMore = false
                complete = !cyclic && loadError == nil
                if cyclic { loadError = "The mailbox list didn't page as expected, so a mailbox may be missing." }
            }
        } catch let APIError.server(status, _) where status == 403 {
            guard scope == self.scope, mine == generation else { return }
            dropDirectory()
        } catch {
            guard scope == self.scope, mine == generation else { return }
            loadError = error.localizedDescription
        }
    }

    /// Searches the whole directory on the server (`q`), so any mailbox the member may use can be found.
    func search(_ api: APIClient, query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        searchGeneration += 1
        let mine = searchGeneration
        guard let scope, readable, trimmed.count >= 2 else {
            searchResults = nil
            isSearching = false
            return
        }
        // Typing settles before the request goes out.
        try? await Task.sleep(for: .milliseconds(300))
        guard mine == searchGeneration, !Task.isCancelled else { return }
        isSearching = true
        defer { if mine == searchGeneration { isSearching = false } }
        do {
            let query: [String: String?] = ["limit": "50", "q": trimmed]
            let page: ListResponse<EmailAccount> = try await scope.run { try await api.get("emails", query: query) }
            guard scope == self.scope, mine == searchGeneration else { return }
            merge(page.data)
            searchResults = page.data
        } catch let APIError.server(status, _) where status == 403 {
            guard scope == self.scope, mine == searchGeneration else { return }
            dropDirectory()
        } catch {
            guard scope == self.scope, mine == searchGeneration else { return }
            searchResults = nil
            loadError = error.localizedDescription
        }
    }

    /// The answer to a pre-send check of the chosen mailbox.
    enum SenderCheck: Equatable {
        /// It can send, as the address the member saw.
        case ok
        /// It cannot send as chosen; nothing goes out, and the member decides what next.
        case refused(String)
        /// Its sending address changed since it was chosen; the member sees the new one before sending.
        case addressChanged(String)
        /// The member does not read the directory, so the server decides when the reply arrives.
        case serverDecides
    }

    /// Reads the chosen mailbox exactly (`GET /emails/{id}`, scoped like the list), right before a send.
    func verify(_ api: APIClient, id: String, expectedAddress: String?) async -> SenderCheck {
        guard let scope else { return .refused("The mailbox list isn't loaded for this workspace, so nothing was sent. Tap Send to try again.") }
        guard !holderOnly else { return .serverDecides }
        do {
            let fresh: EmailAccount = try await scope.run { try await api.get("emails/\(id)") }
            guard scope == self.scope else { return .refused("The workspace changed, so nothing was sent.") }
            merge([fresh])
            gone.remove(id)
            guard fresh.status == "active" else {
                return .refused("\(fresh.email) is not active any more, so nothing was sent. Pick another mailbox in From, or reconnect it under Mailboxes.")
            }
            let now = Self.sendingAddress(fresh)
            if let expectedAddress, now.lowercased() != expectedAddress.lowercased() {
                return .addressChanged(now)
            }
            return .ok
        } catch let APIError.server(status, _) where status == 404 {
            guard scope == self.scope else { return .refused("The workspace changed, so nothing was sent.") }
            accounts.removeAll { $0.id == id }
            gone.insert(id)
            return .refused("This mailbox is no longer connected or no longer yours to use, so nothing was sent. Pick another mailbox in From.")
        } catch let APIError.server(status, _) where status == 403 {
            guard scope == self.scope else { return .refused("The workspace changed, so nothing was sent.") }
            dropDirectory()
            return .refused("Your role no longer lists the workspace's mailboxes, so nothing was sent. The reply can still go from the mailbox holding the conversation.")
        } catch {
            return .refused("Couldn't check the mailbox this sends from, so nothing was sent. Tap Send to try again. \(error.localizedDescription)")
        }
    }

    /// What an exact read of one mailbox found.
    enum Lookup: Equatable {
        case found
        /// Not connected any more, or not one the member may use.
        case gone
        /// The read failed for another reason; nothing is concluded from it.
        case failed
        /// Listing mailboxes is not permitted, so nothing was read.
        case notPermitted
    }

    /// Reads just the `ids` the loaded pages lack (`GET /emails/{id}`), so a reply's sender and holder are always known.
    @discardableResult
    func resolve(_ api: APIClient, ids: [String?]) async -> [String: Lookup] {
        var results: [String: Lookup] = [:]
        var wanted: [String] = []
        for case let id? in ids where !id.isEmpty && !wanted.contains(id) { wanted.append(id) }
        guard let scope else {
            for id in wanted { results[id] = .failed }
            return results
        }
        for id in wanted {
            if holderOnly { results[id] = .notPermitted; continue }
            if account(id) != nil { results[id] = .found; continue }
            do {
                let fresh: EmailAccount = try await scope.run { try await api.get("emails/\(id)") }
                guard scope == self.scope else { results[id] = .failed; continue }
                merge([fresh])
                gone.remove(id)
                results[id] = .found
            } catch let APIError.server(status, _) where status == 404 {
                guard scope == self.scope else { results[id] = .failed; continue }
                gone.insert(id)
                results[id] = .gone
            } catch let APIError.server(status, _) where status == 403 {
                guard scope == self.scope else { results[id] = .failed; continue }
                dropDirectory()
                results[id] = .notPermitted
            } catch {
                results[id] = .failed
            }
        }
        return results
    }

    /// Web's `replyInboxSender`: the active mailbox that emailed them with Reply-To at the holding shared inbox; nil otherwise.
    func replyInboxSender(holder: String, answers: String?) -> String? {
        guard let answers, answers != holder else { return nil }
        guard let sender = account(answers), let inbox = account(holder), sender.status == "active" else { return nil }
        let target = UniboxAddress.bare(sender.replyTo ?? "").lowercased()
        guard !target.isEmpty else { return nil }
        return [inbox.email, inbox.sendAsEmail ?? ""].contains { !$0.isEmpty && $0.trimmingCharacters(in: .whitespaces).lowercased() == target }
            ? answers : nil
    }

    /// Why a reply cannot leave from `id`; nil when it can, or when only the server can tell.
    func senderProblem(_ id: String) -> String? {
        if gone.contains(id) { return "This mailbox is no longer connected or no longer yours to use. Pick another mailbox in From." }
        guard readable else { return nil }
        guard let account = account(id) else {
            return complete ? "This mailbox is no longer connected. Pick another mailbox in From." : nil
        }
        guard account.status == "active" else {
            return "\(account.email) is not active, so it can't send. Pick another mailbox in From, or reconnect it under Mailboxes."
        }
        return nil
    }

    /// Mailboxes a member may pick: active ones, with `keep` (the current pick) listed even when it no longer is.
    func choices(keep: String?) -> [EmailAccount] {
        accounts.filter { $0.status == "active" || $0.id == keep }
    }

    /// What the server appends on send (`signature_sync`): on with a preview, off, none, or unknown.
    func signature(of id: String) -> UniboxSignatureState {
        guard readable, let account = account(id) else { return .unknown }
        let plain = (account.signaturePlain ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let html = (account.signatureHTML ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // The send signs the HTML part from signature_html and the plain part from signature_plain.
        if plain.isEmpty, html.isEmpty { return .absent }
        return account.signatureSync == true ? .on(preview: plain.isEmpty ? nil : plain) : .off
    }

    // MARK: Internals

    private func page(_ api: APIClient, scope: UniboxActionScope, cursor: String?) async throws -> ListResponse<EmailAccount> {
        let query: [String: String?] = ["limit": String(Self.pageSize), "cursor": cursor]
        return try await scope.run { try await api.get("emails", query: query) }
    }

    private func reset() {
        generation += 1
        searchGeneration += 1
        accounts = []
        overviewMailboxes = []
        complete = false
        canLoadMore = false
        nextCursor = nil
        readable = false
        holderOnly = false
        gone = []
        seenCursors = []
        scheduledPending = nil
        scheduledMax = nil
        loadError = nil
        loadedAt = nil
        isLoading = false
        searchResults = nil
        isSearching = false
    }

    /// Permission to read the directory is gone: every detail read under it is dropped, not kept stale.
    private func dropDirectory() {
        accounts = []
        complete = false
        canLoadMore = false
        nextCursor = nil
        seenCursors = []
        readable = false
        holderOnly = true
        gone = []
        loadError = nil
        searchResults = nil
    }

    /// A fresh first read replaces the list; extras found beyond it stay while the read is partial and drop when complete.
    private func replaceList(_ read: [EmailAccount], keepExtras: Bool) {
        var seen: Set<String> = []
        let fresh = read.filter { seen.insert($0.id).inserted }
        accounts = keepExtras ? fresh + accounts.filter { seen.insert($0.id).inserted } : fresh
        for account in fresh { gone.remove(account.id) }
    }

    /// Adds or refreshes mailboxes in place, keeping the list's order.
    private func merge(_ fresh: [EmailAccount]) {
        for account in fresh {
            if let index = accounts.firstIndex(where: { $0.id == account.id }) {
                accounts[index] = account
            } else {
                accounts.append(account)
            }
        }
    }
}

/// The signature a send gets, as the server decides it; the composer never adds one itself.
enum UniboxSignatureState: Equatable {
    case on(preview: String?)
    case off
    case absent
    case unknown

    var label: String {
        switch self {
        case .on: "Signature on: added when this sends"
        case .off: "Signature off: a signature is saved but sync is off, so none is added"
        case .absent: "No signature on this mailbox"
        case .unknown: "Signature not shown to your role"
        }
    }
}

// MARK: - Reply planning

/// Builds composer fields from only the chosen message; unknowns stay empty with a note. Main-actor: it reads the sender directory.
@MainActor
enum UniboxReplyPlanner {
    nonisolated static func direction(message: UniboxMessage, detail: UniboxMessageDetail, holderAddresses: Set<String>) -> UniboxMessageDirection {
        if detail.folder == "sent" || detail.folder == "drafts" { return .sentCopy }
        let from = UniboxAddress.bare(detail.from?.first ?? message.sender).lowercased()
        // Filed as received, but written by the holding mailbox itself: its own copy (a note to self, a Gmail sent copy).
        if !from.isEmpty, holderAddresses.contains(from) { return .sentCopy }
        return .received
    }

    /// The reply context for `message`, or nil when its holding mailbox is not known.
    static func reply(
        to message: UniboxMessage,
        detail: UniboxMessageDetail,
        isNewest: Bool,
        thread: UniboxThread,
        fallbackSubject: String,
        senders: UniboxSenderDirectory
    ) -> UniboxComposeContext? {
        guard let holder = nonEmpty(detail.emailID) ?? nonEmpty(message.emailID) ?? nonEmpty(thread.mailboxID) else { return nil }
        let holderEmail = senders.address(of: holder) ?? (thread.mailboxID == holder ? thread.mailboxEmail : nil)
        var holderAddresses: Set<String> = []
        if let account = senders.account(holder) {
            holderAddresses.insert(account.email.lowercased())
            if let alias = account.sendAsEmail, !alias.isEmpty { holderAddresses.insert(alias.lowercased()) }
        }
        if let holderEmail { holderAddresses.insert(UniboxAddress.bare(holderEmail).lowercased()) }
        var own = senders.ownAddresses
        own.formUnion(holderAddresses)

        let from = detail.from?.first ?? message.sender
        let fromBare = UniboxAddress.bare(from)
        let direction = Self.direction(message: message, detail: detail, holderAddresses: holderAddresses)
        var notes: [String] = []
        var to: [String] = []
        var replyToAddress: String?

        switch direction {
        case .received:
            if fromBare.isEmpty {
                notes.append("This message has no stored sender address, so add who the reply goes to.")
            } else {
                to = [fromBare]
            }
            if let raw = detail.replyTo?.first {
                let bare = UniboxAddress.bare(raw)
                if !bare.isEmpty, bare.lowercased() != fromBare.lowercased(), !own.contains(bare.lowercased()) {
                    replyToAddress = bare
                    notes.append("\(UniboxAddress.display(from)) asks for replies to go to \(bare).")
                }
            }
        case .sentCopy:
            var seen: Set<String> = []
            to = (detail.to ?? message.toAddr ?? [])
                .map(UniboxAddress.bare)
                .filter { !$0.isEmpty && !own.contains($0.lowercased()) && seen.insert($0.lowercased()).inserted }
            notes.append(to.isEmpty
                ? "This is a copy of mail the workspace sent, and none of its recipients is outside the workspace. Add who the reply goes to."
                : "This is a copy of mail the workspace sent, so the reply goes to the people it was sent to.")
        }

        let base = (nonEmpty(detail.subject) ?? nonEmpty(message.subject) ?? fallbackSubject).trimmingCharacters(in: .whitespaces)
        let subject = base.lowercased().hasPrefix("re:") ? base : "Re: \(base.isEmpty ? "(no subject)" : base)"

        var problem: String?
        var inReplyTo: [String] = []
        if let header = nonEmpty(detail.messageID) {
            inReplyTo = [header]
        } else if !isNewest {
            // Without its header the server would answer the newest message instead of this one.
            problem = "This message has no Message-ID, so a reply can't be linked to it. Reply to the newest message, or forward this one."
        }

        let inboxSender = senders.replyInboxSender(holder: holder, answers: message.answersMailboxID)
        let sender = inboxSender ?? holder
        return UniboxComposeContext(
            accountID: sender,
            accountEmail: senders.address(of: sender) ?? (sender == holder ? holderEmail : nil),
            to: to,
            cc: [],
            subject: subject,
            threadID: thread.key,
            inReplyTo: inReplyTo,
            sourceMessageID: message.id,
            source: UniboxReplySource(messageID: message.id, from: from, subject: base,
                                      date: detail.internalDate ?? message.internalDate, direction: direction, isNewest: isNewest),
            holderMailboxID: holder,
            senderReason: inboxSender == nil ? .holder : .answersFromSender,
            problem: problem,
            notes: notes,
            replyToAddress: replyToAddress,
            answered: detail
        )
    }

    /// A forward of `message` from the mailbox holding it; the recipient is left to the member.
    static func forward(_ message: UniboxMessage, detail: UniboxMessageDetail?, isNewest: Bool, thread: UniboxThread,
                        fallbackSubject: String, senders: UniboxSenderDirectory) -> UniboxComposeContext? {
        guard let holder = nonEmpty(detail?.emailID) ?? nonEmpty(message.emailID) ?? nonEmpty(thread.mailboxID) else { return nil }
        let base = (nonEmpty(detail?.subject) ?? nonEmpty(message.subject) ?? fallbackSubject).trimmingCharacters(in: .whitespaces)
        let from = detail?.from?.first ?? message.sender
        let holderEmail = senders.address(of: holder) ?? (thread.mailboxID == holder ? thread.mailboxEmail : nil)
        return UniboxComposeContext(
            accountID: holder,
            accountEmail: holderEmail,
            to: [],
            cc: [],
            subject: base.lowercased().hasPrefix("fwd:") ? base : "Fwd: \(base.isEmpty ? "(no subject)" : base)",
            threadID: thread.key,
            inReplyTo: [],
            forward: UniboxForwardSource(messageID: message.id, from: from, subject: base),
            sourceMessageID: message.id,
            source: UniboxReplySource(messageID: message.id, from: from, subject: base,
                                      date: detail?.internalDate ?? message.internalDate, direction: .received, isNewest: isNewest),
            holderMailboxID: holder
        )
    }

    /// A reply restored from an undone send whose message is no longer loaded: exactly what went out before.
    static func restored(_ snapshot: UniboxReplySnapshot, thread: UniboxThread, senders: UniboxSenderDirectory) -> UniboxComposeContext? {
        guard let sender = snapshot.senderMailboxID ?? snapshot.holderMailboxID ?? thread.mailboxID else { return nil }
        return UniboxComposeContext(
            accountID: sender,
            accountEmail: snapshot.senderEmail ?? senders.address(of: sender),
            to: snapshot.to,
            cc: snapshot.cc,
            subject: snapshot.subject,
            threadID: thread.key,
            inReplyTo: snapshot.inReplyTo ?? [],
            forward: snapshot.forward,
            sourceMessageID: snapshot.sourceMessageID,
            holderMailboxID: snapshot.holderMailboxID,
            chosenSenderID: snapshot.senderMailboxID,
            // A reply that named no parent header answers whatever is newest now, so it waits for the member.
            problem: snapshot.forward == nil && (snapshot.inReplyTo ?? []).isEmpty && snapshot.sourceMessageID != nil
                ? "The message this reply answered isn't loaded any more. Open the conversation's newest messages and reply from there."
                : nil
        )
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        return value
    }
}

// MARK: - From picker

/// Reply sender picker: active visible mailboxes, default first; an inactive one stays only while it's the current pick.
struct UniboxSenderPicker: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let senders: UniboxSenderDirectory
    let defaultID: String
    let holderID: String?
    let defaultReason: UniboxSenderReason
    @Binding var selection: String

    @State private var query = ""

    /// A search of two or more characters lists what the server found across the whole directory.
    private var searching: Bool { query.trimmingCharacters(in: .whitespaces).count >= 2 && senders.searchResults != nil }

    private var rows: [EmailAccount] {
        let all = searching
            ? (senders.searchResults ?? []).filter { $0.status == "active" || $0.id == selection }
            : senders.choices(keep: selection)
        let ranked = all.sorted { lhs, rhs in
            let left = rank(lhs.id), right = rank(rhs.id)
            if left != right { return left < right }
            return lhs.email.lowercased() < rhs.email.lowercased()
        }
        let trimmed = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty, !searching else { return ranked }
        return ranked.filter {
            $0.email.lowercased().contains(trimmed) || ($0.name ?? "").lowercased().contains(trimmed)
                || ($0.sendAsEmail ?? "").lowercased().contains(trimmed)
        }
    }

    private func rank(_ id: String) -> Int {
        if id == defaultID { return 0 }
        if id == holderID { return 1 }
        return 2
    }

    var body: some View {
        NavigationStack {
            List {
                if !senders.complete || senders.loadError != nil {
                    Text(senders.loadError.map { "Some mailboxes couldn't be read. \($0)" }
                         ?? (senders.canLoadMore
                             ? "Showing the first mailboxes. Search, or show more at the end of the list, to find another."
                             : "Only part of the mailbox list loaded, so a mailbox may be missing here."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(rows) { account in
                    Button {
                        selection = account.id
                        dismiss()
                    } label: {
                        row(account)
                    }
                    .disabled(account.status != "active")
                    .accessibilityAddTraits(account.id == selection ? .isSelected : [])
                }
                if rows.isEmpty, !senders.isSearching {
                    Text(query.isEmpty ? "No active mailbox you can send from." : "No mailbox matches \"\(query)\".")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if senders.isSearching {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Searching all mailboxes").font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                } else if !searching, senders.canLoadMore {
                    Button {
                        Task { await senders.loadMore(env.api) }
                    } label: {
                        HStack(spacing: 8) {
                            if senders.isLoading { ProgressView().controlSize(.small) }
                            Text(senders.isLoading ? "Loading more mailboxes" : "Show more mailboxes")
                        }
                        .frame(minHeight: 44)
                    }
                    .disabled(senders.isLoading)
                    .accessibilityHint("Or search to find any mailbox you can send from")
                }
            }
            .listStyle(.plain)
            .navigationTitle("Send from")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search mailboxes")
            // The server searches every mailbox the member may use, not only the pages loaded.
            .task(id: query) { await senders.search(env.api, query: query) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .overlay {
                if senders.isLoading, senders.accounts.isEmpty { ProgressView() }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func row(_ account: EmailAccount) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(account.sendAsEmail.flatMap { $0.isEmpty ? nil : $0 } ?? account.email)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if let name = account.name, !name.isEmpty {
                    Text(name)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let tag = tag(account) {
                    Text(tag)
                        .font(.footnote)
                        .foregroundStyle(account.status == "active" ? WTheme.accent : WTheme.negative)
                }
            }
            Spacer(minLength: 8)
            if account.id == selection {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(WTheme.accent)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func tag(_ account: EmailAccount) -> String? {
        if account.status != "active" { return "Not active, can't send" }
        if account.id == defaultID, defaultReason == .answersFromSender { return "Emailed them; replies come to the shared inbox" }
        if account.id == holderID { return "Holds this message" }
        return nil
    }
}

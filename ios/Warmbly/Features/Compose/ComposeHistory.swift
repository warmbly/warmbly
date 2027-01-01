import SwiftUI

// MARK: - Store

/// One page of `GET /v1/unibox`: one row per conversation, newest first.
private struct ComposeHistoryPage: Codable, Sendable {
    var data: [UniboxMessage]?
    var pagination: UniboxCPagination?
}

/// Conversations with one recipient (`GET /v1/unibox?address=`); previews only, nothing loads bodies, marks read or writes.
@MainActor
@Observable
final class ComposeHistoryStore {
    enum Tab: String, CaseIterable, Identifiable, Sendable {
        case conversations, sent
        var id: String { rawValue }
        var title: String { self == .sent ? "Sent" : "Conversations" }
    }

    enum Phase: Equatable {
        case idle, loading, loaded
        /// The server refused the read (permission, plan or scope); retrying alone will not help.
        case denied(String)
        /// The read failed in transit; a retry may succeed.
        case failed(String)
    }

    /// Everything one list depends on; any change starts a new list.
    struct Key: Equatable {
        var address: String
        var tab: Tab
        var query: String
        var scope: UniboxActionScope
    }

    private(set) var rows: [UniboxMessage] = []
    private(set) var phase: Phase = .idle
    private(set) var hasMore = false
    private(set) var loadingMore = false
    private(set) var moreError: String?
    /// The server kept answering with the same cursor or empty pages, so paging stopped.
    private(set) var stalled = false
    private(set) var key: Key?

    private var cursor: String?
    private var seenCursors: Set<String> = []
    private var generation = 0

    private static let pageSize = 50

    /// Forgets every row, for a recipient, workspace or access change.
    func reset() {
        generation += 1
        rows = []
        phase = .idle
        hasMore = false
        loadingMore = false
        moreError = nil
        stalled = false
        cursor = nil
        seenCursors = []
        key = nil
    }

    /// Reads the first page for `key`; rows of another key are dropped before the request.
    func load(_ api: APIClient, key next: Key) async {
        if next != key { reset() }
        generation += 1
        let gen = generation
        key = next
        phase = .loading
        moreError = nil
        stalled = false
        cursor = nil
        seenCursors = []
        do {
            let page = try await read(api, key: next, cursor: nil)
            guard gen == generation, key == next else { return }
            rows = []
            apply(page, requested: nil)
            phase = .loaded
        } catch is CancellationError {
            guard gen == generation else { return }
            // A cancelled first read leaves nothing half shown; the next appearance asks again.
            if rows.isEmpty { phase = .idle }
        } catch {
            guard gen == generation, key == next else { return }
            if Self.dropsScope(error) {
                reset()
                return
            }
            phase = Self.denial(error).map(Phase.denied) ?? .failed(Self.message(error))
        }
    }

    /// Reads the next page with the cursor the last one returned.
    func loadMore(_ api: APIClient) async {
        guard let current = key, hasMore, !loadingMore, phase == .loaded, let requested = cursor else { return }
        let gen = generation
        loadingMore = true
        moreError = nil
        defer { if gen == generation { loadingMore = false } }
        do {
            let page = try await read(api, key: current, cursor: requested)
            guard gen == generation, key == current else { return }
            apply(page, requested: requested)
        } catch is CancellationError {
            return
        } catch {
            guard gen == generation, key == current else { return }
            if Self.dropsScope(error) {
                reset()
                return
            }
            moreError = Self.denial(error) ?? Self.message(error)
        }
    }

    private func read(_ api: APIClient, key: Key, cursor: String?) async throws -> ComposeHistoryPage {
        let query: [String: String?] = [
            "address": key.address,
            "direction": key.tab == .sent ? "sent" : nil,
            "subject": key.query.isEmpty ? nil : key.query,
            "snoozed": "any",
            "include_archived": "true",
            "limit": String(Self.pageSize),
            "cursor": cursor,
        ]
        return try await key.scope.run { try await api.get("unibox", query: query) }
    }

    private func apply(_ page: ComposeHistoryPage, requested: String?) {
        let incoming = page.data ?? []
        var known = Set(rows.map(\.threadKey))
        for row in incoming where known.insert(row.threadKey).inserted {
            rows.append(row)
        }
        let next = page.pagination?.nextCursor ?? ""
        let more = page.pagination?.hasMore == true && !next.isEmpty
        if let requested { seenCursors.insert(requested) }
        // A cursor already asked for, or a page with nothing in it, would page forever.
        if more, seenCursors.contains(next) || next == requested || (incoming.isEmpty && requested != nil) {
            stalled = true
            hasMore = false
            cursor = nil
            return
        }
        hasMore = more
        cursor = more ? next : nil
    }

    /// A sign-out, server or workspace change: the list belongs to none of what is open now.
    private static func dropsScope(_ error: Error) -> Bool {
        error is RequestScopeError
    }

    private static func denial(_ error: Error) -> String? {
        switch error {
        case let APIError.server(status, payload) where status == 403 || status == 404:
            return payload?.message ?? "Your access doesn't include this history."
        case APIError.unauthorized:
            return "Sign in again to read this history."
        default:
            return nil
        }
    }

    private static func message(_ error: Error) -> String {
        switch error {
        case APIError.rateLimited:
            "Too many requests. Wait a moment and try again."
        case let APIError.server(_, payload):
            payload?.message ?? "The server couldn't read this history."
        default:
            "Couldn't reach the server. Check your connection."
        }
    }

    /// The bare address, when it is one a history read can be scoped to.
    static func scopedAddress(_ raw: String) -> String? {
        let bare = UniboxAddress.bare(raw).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = bare.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
              !parts[1].hasPrefix("."), !parts[1].hasSuffix("."),
              !bare.contains(where: { $0.isWhitespace || $0 == "," || $0 == ";" }) else { return nil }
        return bare
    }
}

// MARK: - Sheet

/// History with the first recipient, as a sheet over the composer so the draft and autosave are untouched.
struct ComposeHistorySheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    /// The inbox list behind the composer, when it was opened from one; told about changes made here.
    @Environment(\.uniboxThreadFiled) private var listFiled
    @Environment(\.uniboxThreadSeen) private var listSeen

    /// The composer this history belongs to; its workspace, sign-in and server scope every read.
    let compose: ComposeStore
    /// Bare recipient address.
    let address: String
    /// The contact's name, when the member may read contacts and the server matched one.
    let displayName: String?
    /// "Usually from …", from the candidate scoring for this same address.
    let affinity: String?

    @State private var history = ComposeHistoryStore()
    @State private var tab: ComposeHistoryStore.Tab = .conversations
    @State private var query = ""
    @State private var settledQuery = ""
    @State private var scope: UniboxActionScope?
    @State private var path: [UniboxThread] = []

    /// Reading needs inbox access in the composer's own workspace; a partner pause leaves reads on.
    private var allowed: Bool {
        !env.session.restricted && env.session.can(.accessUnibox) && compose.belongs(to: env.session.workspaceOwner)
    }

    /// Workspace mailboxes this window knows, for naming the latest message as yours.
    private var ownAddresses: Set<String> {
        Set(compose.candidates.map { $0.email.lowercased() })
    }

    private var loadID: String {
        [address, tab.rawValue, settledQuery, env.session.shellIdentity, allowed ? "1" : "0"].joined(separator: "|")
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                header
                content
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(WTheme.canvas)
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search this history")
            .refreshable { await reload() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Back to draft") { dismiss() }
                }
            }
            .navigationDestination(for: UniboxThread.self) { thread in
                UniboxThreadView(thread: thread)
                    // Opened inside this sheet: leaving or filing pops back here, never the pane behind the composer.
                    .environment(\.closeDetail, nil)
                    .environment(\.uniboxThreadFiled, { key, folder in
                        listFiled?(key, folder)
                        Task { await reload() }
                    })
                    .environment(\.uniboxThreadSeen, { key, unread, seenScope in
                        // Only a change in the scope this history reads updates it; the list checks its own.
                        listSeen?(key, unread, seenScope)
                        if seenScope == scope { Task { await reload() } }
                    })
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationSizing(.form)
        .task(id: query) {
            // Debounced so each keystroke is not its own request.
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != settledQuery, !trimmed.isEmpty {
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled else { return }
            settledQuery = trimmed
        }
        .task(id: loadID) { await reload() }
        .onChange(of: allowed) {
            // Access or workspace lost: the rows go and the open reader closes.
            if !allowed {
                history.reset()
                path = []
            }
        }
    }

    private func reload() async {
        guard allowed, let owner = compose.owner, let identity = compose.identity,
              compose.origin == APIClient.originKey() else {
            history.reset()
            scope = nil
            return
        }
        let current = UniboxActionScope(owner: owner, identity: identity, origin: compose.origin)
        // The sign-in on screen must still be the one the composer pinned.
        guard await current.isCurrent(env), !Task.isCancelled, allowed else {
            history.reset()
            scope = nil
            return
        }
        scope = current
        await history.load(env.api, key: .init(address: address, tab: tab, query: settledQuery, scope: current))
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
                Text("With \(displayName ?? address)")
                    .lineLimit(1)
            }
            .font(.system(size: 10, weight: .semibold))
            .textCase(.uppercase)
            .tracking(1.2)
            .foregroundStyle(WTheme.inkTertiary)
            if displayName != nil {
                Text(address)
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
            }
            if let affinity {
                Text(affinity)
                    .font(.footnote)
                    .foregroundStyle(Tone.emerald.color)
                    .lineLimit(1)
            }
            Picker("Show", selection: $tab) {
                ForEach(ComposeHistoryStore.Tab.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
        }
        .padding(.vertical, 4)
        .listRowBackground(WTheme.canvas)
        .listRowSeparator(.hidden)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if !allowed {
            stateRow(
                title: "History unavailable",
                message: compose.belongs(to: env.session.workspaceOwner)
                    ? "Your access to this workspace doesn't include the inbox."
                    : "This draft belongs to another workspace. Switch back to read its history.",
                symbol: "lock"
            )
        } else {
            switch history.phase {
            case .idle, .loading:
                if history.rows.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                    .padding(.vertical, 24)
                    .listRowBackground(WTheme.canvas)
                    .listRowSeparator(.hidden)
                    .accessibilityLabel("Loading history")
                } else {
                    rowsSection
                }
            case let .denied(message):
                stateRow(title: "Can't read this history", message: message, symbol: "lock")
            case let .failed(message):
                stateRow(title: "Couldn't load history", message: message, symbol: "wifi.exclamationmark",
                         ctaTitle: "Try again") { Task { await reload() } }
            case .loaded:
                if history.rows.isEmpty {
                    emptyRow
                } else {
                    rowsSection
                }
            }
        }
    }

    private var emptyRow: some View {
        let searching = !settledQuery.isEmpty
        let title: String
        let message: String
        if searching {
            title = "No matches"
            message = "Nothing with \(address) matches \"\(settledQuery)\"."
        } else if tab == .sent {
            title = "Nothing sent yet"
            message = "Emails you send to this address show up here."
        } else {
            title = "No conversations yet"
            message = "This will be your first exchange with this address."
        }
        return stateRow(title: title, message: message, symbol: tab == .sent ? "paperplane" : "tray")
    }

    @ViewBuilder
    private var rowsSection: some View {
        ForEach(history.rows) { row in
            Button {
                open(row)
            } label: {
                historyRow(row)
            }
            .buttonStyle(.plain)
            .listRowBackground(WTheme.canvas)
            .listRowSeparatorTint(WTheme.hairline)
        }
        footer
    }

    @ViewBuilder
    private var footer: some View {
        if history.loadingMore {
            HStack {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
            .listRowBackground(WTheme.canvas)
            .listRowSeparator(.hidden)
        } else if let error = history.moreError {
            VStack(spacing: 6) {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(WTheme.negative)
                    .multilineTextAlignment(.center)
                Button("Try again") { Task { await history.loadMore(env.api) } }
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity)
            .listRowBackground(WTheme.canvas)
            .listRowSeparator(.hidden)
        } else if history.hasMore {
            Button {
                Task { await history.loadMore(env.api) }
            } label: {
                Text("Load more")
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .listRowBackground(WTheme.canvas)
            .listRowSeparator(.hidden)
        } else if history.stalled {
            Text("The server stopped returning new results, so older history isn't shown.")
                .font(.footnote)
                .foregroundStyle(WTheme.inkTertiary)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
                .listRowBackground(WTheme.canvas)
                .listRowSeparator(.hidden)
        }
    }

    /// Who wrote the latest message, only where the row says so for certain.
    private enum Author { case them, you, sent, unknown }

    private func author(_ row: UniboxMessage) -> Author {
        if tab == .sent { return .sent }
        let from = row.senderBare.lowercased()
        if from == address { return .them }
        if !from.isEmpty, ownAddresses.contains(from) { return .you }
        // The known mailbox list can be incomplete, so an unknown sender is named by neither side.
        return .unknown
    }

    private func historyRow(_ row: UniboxMessage) -> some View {
        let who = author(row)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: who == .them ? "arrow.down.left" : (who == .unknown ? "envelope" : "paperplane"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(who == .them || who == .unknown ? WTheme.inkTertiary : WTheme.accent)
                .frame(width: 24, height: 24)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.subject.flatMap { $0.isEmpty ? nil : $0 } ?? "(no subject)")
                        .font(.system(size: 15, weight: row.isUnread ? .semibold : .medium))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    if let count = row.messageCount, count > 1 {
                        Text("×\(count)")
                            .font(WFont.meta(11))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                    Spacer(minLength: 6)
                    Text(UniboxFormat.listTime(row.internalDate))
                        .font(WFont.meta(11))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkTertiary)
                }
                Text(authorLine(row, who))
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
                if let snippet = row.snippet?.trimmingCharacters(in: .whitespacesAndNewlines), !snippet.isEmpty {
                    Text(snippet)
                        .font(.footnote)
                        .foregroundStyle(WTheme.inkTertiary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the conversation")
    }

    private func authorLine(_ row: UniboxMessage, _ who: Author) -> String {
        switch who {
        case .them: return "Latest from \(row.senderDisplay)"
        case .you: return "Latest from you · \(row.senderBare)"
        case .sent: return row.senderBare.isEmpty ? "Sent" : "Sent from \(row.senderBare)"
        case .unknown: return row.senderBare.isEmpty ? "Conversation" : "Latest from \(row.senderBare)"
        }
    }

    /// Opens the conversation in the inbox reader, only while this history's scope is still on screen.
    private func open(_ row: UniboxMessage) {
        guard allowed, let scope else { return }
        Task {
            guard await scope.isCurrent(env), allowed, history.key?.scope == scope else { return }
            path.append(UniboxThread(key: row.threadKey, mailboxID: row.emailID, mailboxEmail: nil, subject: row.subject))
        }
    }

    private func stateRow(title: String, message: String, symbol: String,
                          ctaTitle: String? = nil, cta: (() -> Void)? = nil) -> some View {
        EmptyStateView(title: title, message: message, symbol: symbol, ctaTitle: ctaTitle, cta: cta)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .listRowBackground(WTheme.canvas)
            .listRowSeparator(.hidden)
    }
}

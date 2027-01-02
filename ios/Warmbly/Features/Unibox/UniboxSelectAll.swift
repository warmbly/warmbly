import SwiftUI

// MARK: - Models

/// `GET /v1/unibox/thread-ids`: each conversation's thread id, or its message id when it has none.
struct UniboxThreadIDPage: Codable, Sendable {
    var data: [String]?
    var pagination: UniboxCPagination?
}

/// Every conversation one exact list held when it was read.
struct UniboxWholeView: Equatable, Sendable {
    /// The most conversations one selection holds.
    static let max = 10_000

    var listKey: String
    var ids: [String]
    /// The view holds more than one selection may.
    var capped: Bool
}

/// A bulk change that takes several requests, while it runs.
struct UniboxBulkProgress: Equatable, Sendable {
    var verb: String
    var done: Int
    var total: Int

    var text: String { "\(verb) \(done.formatted()) of \(total.formatted())" }
}

/// Why a list can't be shown as asked, in place of a wider one.
struct UniboxListRefusal: Error {
    var notice: String
}

/// Inbox routes newer than some self-hosted servers.
enum UniboxOptionalRoute {
    /// An older server reads the path as a message id or doesn't have it.
    static func isMissing(_ error: Error) -> Bool {
        guard case let APIError.server(status, payload) = error else { return false }
        switch status {
        case 404, 405: return true
        case 400: return payload?.message?.lowercased().contains("uuid") == true
        default: return false
        }
    }

    /// Missing, or not on the older server's list of routes for a restricted member.
    static func isUnavailable(_ error: Error) -> Bool {
        if case let APIError.server(status, _) = error, status == 403 { return true }
        return isMissing(error)
    }
}

// MARK: - Bar

/// Under the selection bar while every loaded row is ticked: how many that is, and the offer to take the rest.
struct UniboxSelectAllBar: View {
    let store: UniboxStore
    /// Conversations selected now.
    let count: Int
    /// Set once the whole view is selected.
    let taken: UniboxWholeView?
    /// "in Inbox", "matching your filters".
    let place: String
    let onSelectAll: (UniboxWholeView) -> Void
    let onClear: () -> Void

    @Environment(AppEnvironment.self) private var env
    @State private var offer: UniboxWholeView?
    /// The list changed under the offer; it can't be taken until its ids are read again.
    @State private var stale = false
    @State private var failed = false
    @State private var unsupported = false
    @State private var attempt = 0

    private struct ReadKey: Hashable {
        let list: String
        let attempt: Int
        let active: Bool
        let pulse: Int
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { pieces }
            VStack(spacing: 0) { pieces }
        }
        .font(.footnote)
        .foregroundStyle(WTheme.ink)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, minHeight: 44)
        .padding(.horizontal, 16)
        .background(WTheme.accentSoft)
        .overlay(alignment: .bottom) { Hairline() }
        .task(id: readKey) { await read() }
    }

    private var readKey: ReadKey {
        ReadKey(list: store.listKey, attempt: attempt, active: taken == nil,
                pulse: taken == nil ? env.realtime.pulse(for: .unibox) : 0)
    }

    @ViewBuilder
    private var pieces: some View {
        Text(status)
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
        if taken != nil {
            link("Clear selection", action: onClear)
        } else if let offer, offer.listKey == store.listKey {
            link("Select \(offer.capped ? "the first" : "all") \(offer.ids.count.formatted()) \(place)") { onSelectAll(offer) }
                .disabled(stale)
                .opacity(stale ? 0.6 : 1)
        } else if failed {
            link("Couldn't count the rest. Try again") { attempt += 1 }
        } else if !unsupported {
            Text("Counting the rest…")
                .foregroundStyle(WTheme.inkSecondary)
                .frame(minHeight: 32)
        }
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(WTheme.accentDeep)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TapScaleStyle())
    }

    private var status: String {
        guard let taken else {
            return "\(count.formatted()) loaded \(count == 1 ? "conversation" : "conversations") selected."
        }
        let total = taken.ids.count
        if count < total { return "\(count.formatted()) of \(total.formatted()) conversations \(place) are selected." }
        if count > total { return "\(count.formatted()) conversations selected." }
        return "\(taken.capped ? "The first" : "All") \(total.formatted()) conversations \(place) are selected."
    }

    /// Ids are read when the offer appears and again after a change, never kept from an earlier selection.
    private func read() async {
        guard taken == nil else {
            offer = nil
            return
        }
        if offer?.listKey != store.listKey { offer = nil }
        stale = offer != nil
        failed = false
        unsupported = store.readsWholeViews == false
        guard !unsupported else { return }
        try? await Task.sleep(for: .milliseconds(stale ? 800 : 200))
        guard !Task.isCancelled else { return }
        do {
            let view = try await store.wholeView(env.api)
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { offer = view }
            stale = false
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            offer = nil
            if store.readsWholeViews == false { unsupported = true } else { failed = true }
        }
    }
}

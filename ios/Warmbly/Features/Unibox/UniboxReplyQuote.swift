import SwiftUI

// MARK: - Models

/// An earlier message a reply can quote below the one it answers.
struct UniboxQuotedParent: Codable, Identifiable, Sendable, Equatable {
    var id: String
    var from: String?
    var date: Date?
    var bodyPlain: String?

    enum CodingKeys: String, CodingKey {
        case id, from, date
        case bodyPlain = "body_plain"
    }
}

/// `GET /v1/unibox/:id/reply-history`, nearest message first.
struct UniboxReplyHistory: Codable, Sendable {
    var messages: [UniboxQuotedParent]?
    /// `unavailable`, `limited` or `unlinked`; absent when everything was found.
    var notice: String?
}

/// What a reply quotes, kept with its draft and with an undone send.
struct UniboxQuoteChoice: Equatable, Sendable {
    /// The reply goes out without any quote.
    var off = false
    /// The earlier messages to quote: nil takes what is found, empty quotes only the answered message.
    var parents: [String]?
}

// MARK: - Store

/// The quote under one reply: the answered message, the earlier ones found for it, and the member's choice.
@MainActor
@Observable
final class UniboxReplyQuote {
    var choice: UniboxQuoteChoice
    /// The answered message; nil hides quoting (a forward, or the inbox agent's draft).
    let messageID: String?

    private(set) var original: UniboxMessageDetail?
    private(set) var originalFailed = false
    private(set) var history: UniboxReplyHistory?
    private(set) var historyFailed = false
    private(set) var isLoading = false
    /// The server is too old to quote, so nothing here may say that it will.
    private(set) var unsupported = false
    private var generation = 0

    init(messageID: String?, original: UniboxMessageDetail?, choice: UniboxQuoteChoice) {
        self.messageID = messageID
        self.original = original
        self.choice = choice
    }

    var isOffered: Bool { messageID != nil && !unsupported }
    /// Only a preview of the answered message is stored, so the server quotes nothing.
    var isTruncated: Bool { original?.bodyTruncated == true }
    var isQuoting: Bool { isOffered && !choice.off && !isTruncated }

    private var found: [UniboxQuotedParent] { history?.messages ?? [] }
    var foundIDs: [String] { found.map(\.id) }

    /// The message answers another one, or an earlier session already chose what to quote.
    private var expectsParents: Bool {
        if choice.parents?.isEmpty == false { return true }
        guard let original else { return true }
        return original.inReplyTo?.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? false
    }

    /// The history has not been answered yet, including before its first read starts.
    private var isUnsettled: Bool { isLoading || (history == nil && !historyFailed) }

    /// Send waits only while there are earlier messages to expect.
    var isWaiting: Bool { isQuoting && isUnsettled && expectsParents }

    /// The chosen messages are not the ones found now, so the member chooses again before sending.
    var hasChanged: Bool {
        guard isQuoting, !isUnsettled, let pinned = choice.parents, !pinned.isEmpty else { return false }
        return pinned != foundIDs
    }

    /// The earlier messages that go out with this reply.
    var included: [UniboxQuotedParent] {
        guard isQuoting, !isUnsettled, !hasChanged, choice.parents?.isEmpty != true else { return [] }
        return found
    }

    /// What the recipient sees less of than the conversation holds, and whether asking again can help.
    var notice: (text: String, canRetry: Bool)? {
        guard isOffered, !choice.off, !isLoading else { return nil }
        if isTruncated { return ("Only a preview is stored. Your reply will go out without a quote.", true) }
        guard choice.parents?.isEmpty != true else { return nil }
        if (historyFailed && expectsParents) || history?.notice == "unavailable" {
            return ("Some earlier messages couldn’t load. Only the messages shown will be quoted.", true)
        }
        switch history?.notice {
        case "limited": return ("This conversation is long. Only the history shown will be quoted.", false)
        case "unlinked": return ("Earlier messages couldn’t be matched. Only the messages shown will be quoted.", true)
        default: return nil
        }
    }

    /// The choice that reproduces exactly what went out, for an undone send.
    var sentChoice: UniboxQuoteChoice {
        guard isOffered else { return choice }
        return isQuoting ? UniboxQuoteChoice(parents: included.map(\.id)) : UniboxQuoteChoice(off: true)
    }

    func include(_ on: Bool) {
        choice = UniboxQuoteChoice(off: !on)
    }

    func quoteOnlyAnswered() {
        choice.parents = []
    }

    func includeFound() {
        choice.parents = foundIDs
    }

    /// The server found other messages than the ones sent: they stay chosen, so the member sees the change.
    func serverFoundChange(_ api: APIClient, scope: UniboxActionScope?) async {
        choice.parents = included.map(\.id)
        await load(api, scope: scope, force: true)
    }

    func load(_ api: APIClient, scope: UniboxActionScope?, force: Bool = false) async {
        guard let messageID, let scope, !choice.off, !unsupported else { return }
        guard force || history == nil else { return }
        generation += 1
        let gen = generation
        isLoading = true
        defer { if gen == generation { isLoading = false } }
        if original == nil || (force && isTruncated) {
            do {
                // A read of the stored copy; it marks nothing seen.
                let detail: UniboxMessageDetail = try await scope.run {
                    try await api.get("unibox/\(messageID)", query: ["mark_seen": "false"])
                }
                guard gen == generation else { return }
                original = detail
                originalFailed = false
            } catch {
                guard gen == generation, !(error is CancellationError) else { return }
                originalFailed = true
            }
        }
        guard !isTruncated else { return }
        do {
            let read: UniboxReplyHistory = try await scope.run { try await api.get("unibox/\(messageID)/reply-history") }
            guard gen == generation else { return }
            history = read
            historyFailed = false
        } catch let APIError.server(status, payload) where status == 404 && payload == nil {
            // A route this server doesn't have; it quotes nothing on send either.
            guard gen == generation else { return }
            unsupported = true
        } catch {
            guard gen == generation, !(error is CancellationError) else { return }
            history = nil
            historyFailed = true
        }
    }
}

// MARK: - Section

/// What the reply quotes, folded under its fields, with the choices about it.
struct UniboxQuoteSection: View {
    let quote: UniboxReplyQuote
    let source: UniboxReplySource?
    /// The sending mailbox's clock, which the server writes the attribution in.
    let timeZone: TimeZone
    let onRetry: () -> Void

    @State private var open = false
    @State private var bodyHeight: CGFloat = 80

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if quote.choice.off {
                choiceButton("Include the original message", symbol: "text.quote") { quote.include(true) }
                    .padding(.horizontal, 16)
            } else {
                toggle
                if let notice = quote.notice { noticeLine(notice.text, canRetry: notice.canRetry) }
                if quote.hasChanged { changedLine }
                choices
                if open { preview }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.surface)
        .animation(.snappy, value: quote.choice)
        .animation(.snappy, value: quote.isLoading)
    }

    private var title: String {
        if quote.isWaiting { return "Loading quoted history…" }
        if quote.isTruncated { return "Quote unavailable" }
        let count = quote.included.count
        return count > 0 ? "All recipients will see \(count + 1) quoted messages" : "Quoted message"
    }

    private var toggle: some View {
        Button {
            withAnimation(.snappy) { open.toggle() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "text.quote")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WTheme.inkSecondary)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WTheme.ink)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if quote.isWaiting {
                    ProgressView().controlSize(.small)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WTheme.inkTertiary)
                    .rotationEffect(.degrees(open ? 180 : 0))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(open ? "Hides what will be quoted" : "Shows what will be quoted")
    }

    private func noticeLine(_ text: String, canRetry: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text)
                .font(.footnote)
                .foregroundStyle(WTheme.warning)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if canRetry {
                Button("Retry", action: onRetry)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(WTheme.accentDeep)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, canRetry ? 0 : 8)
    }

    private var changedLine: some View {
        Text("The saved history has changed. Choose what to quote.")
            .font(.footnote)
            .foregroundStyle(WTheme.warning)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
    }

    @ViewBuilder
    private var choices: some View {
        let included = !quote.included.isEmpty
        let found = quote.foundIDs.count
        let canInclude = !included && found > 0
        if quote.isQuoting, !quote.isLoading, included || quote.hasChanged || canInclude {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { choiceButtons(included: included, canInclude: canInclude, found: found) }
                VStack(alignment: .leading, spacing: 0) { choiceButtons(included: included, canInclude: canInclude, found: found) }
            }
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private func choiceButtons(included: Bool, canInclude: Bool, found: Int) -> some View {
        if included || quote.hasChanged {
            choiceButton("Quote only this message") { quote.quoteOnlyAnswered() }
        }
        if canInclude {
            choiceButton("Include \(found) earlier \(found == 1 ? "message" : "messages")") { quote.includeFound() }
        }
    }

    private func choiceButton(_ title: String, symbol: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(WTheme.accentDeep)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Preview

    private var preview: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !quote.isTruncated {
                        quoted(attribution(originalFrom, quote.original?.date ?? quote.original?.internalDate ?? source?.date)) { originalBody }
                    }
                    ForEach(quote.included) { parent in
                        quoted(attribution(parent.from ?? "Someone", parent.date)) {
                            quotedText(parent.bodyPlain ?? "")
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
            }
            .frame(maxHeight: 216)
            Button("Remove the quoted message") {
                open = false
                quote.include(false)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(WTheme.negative)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .padding(.horizontal, 16)
        }
        .transition(.opacity)
    }

    private func quoted(_ attribution: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(attribution)
                .font(.caption)
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            content()
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle().fill(WTheme.hairlineStrong).frame(width: 2)
                }
        }
    }

    private func quotedText(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(WTheme.ink)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var originalBody: some View {
        if let original = quote.original {
            if let text = UniboxWebView.nativeText(html: original.bodyHTML, plain: original.bodyPlain) {
                quotedText(text)
            } else {
                UniboxWebView(html: original.bodyHTML, plain: original.bodyPlain, height: $bodyHeight, isPreview: true)
                    .frame(height: bodyHeight)
            }
        } else if quote.originalFailed {
            Text("Couldn't load the preview. The message is still quoted when you send.")
                .font(.footnote)
                .foregroundStyle(WTheme.inkSecondary)
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    private var originalFrom: String {
        if let from = quote.original?.from, !from.isEmpty { return from.joined(separator: ", ") }
        if let from = source?.from, !from.isEmpty { return from }
        return "Someone"
    }

    /// "On Mon, Dec 21, 2026 at 12:06 AM Ana <ana@acme.com> wrote:", as the server writes it.
    private func attribution(_ from: String, _ date: Date?) -> String {
        guard let date, date.timeIntervalSince1970 > 0 else { return "\(from) wrote:" }
        var style = Date.FormatStyle(locale: Locale(identifier: "en_US"), timeZone: timeZone)
        style = style.weekday(.abbreviated).month(.abbreviated).day().year()
        let time = Date.FormatStyle(locale: Locale(identifier: "en_US"), timeZone: timeZone).hour().minute()
        return "On \(date.formatted(style)) at \(date.formatted(time)) \(from) wrote:"
    }
}

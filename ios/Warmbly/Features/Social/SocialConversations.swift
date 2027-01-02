import Combine
import Foundation
import SwiftUI

/// `GET /social/conversations` (access_unibox), optionally narrowed to an account or contact; the account filter needs manage_emails.
struct SocialInbox: View {
    @Environment(AppEnvironment.self) private var env
    var account = ""
    var contact = ""
    @State private var chosenAccount = ""
    @State private var channel = ""
    @State private var unread = false

    var body: some View {
        let filterAccount = account.isEmpty ? chosenAccount : account
        let query = ["account_id": filterAccount, "contact_id": contact, "channel": channel, "unread": unread ? "true" : "", "limit": "50"]
            .filter { !$0.value.isEmpty }
        WorkspaceScreen("Conversations", .init("social/conversations", query: query)) { page, _ in
            Section {
                Picker("Network", selection: $channel) {
                    Text("All networks").tag("")
                    ForEach(SocialChannelRules.all, id: \.self) { Text($0.workspaceLabel).tag($0) }
                }
                if account.isEmpty && env.session.can(.manageEmails) {
                    SocialAccountPicker(title: "Account", selection: $chosenAccount)
                }
                Toggle("Unread only", isOn: $unread)
            }
            Section {
                WorkspaceRows(page.rows, empty: unread ? "No unread conversations." : "No conversations match.") { thread in
                    NavigationLink { SocialThread(thread: thread) } label: { SocialConversationRow(thread: thread) }
                }
            }
        }
    }
}

private struct SocialConversationRow: View {
    let thread: WorkspaceDocument

    var body: some View {
        let unread = thread.int("unread_count")
        let participant = thread.object("participant")
        let network = thread.text("channel").workspaceLabel
        let subtitle = SocialThread.subtitle(participant)
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: unread > 0 ? "bubble.left.fill" : "bubble.left")
                .foregroundStyle(WTheme.accentDeep)
                .frame(width: 34, height: 34)
                .background(WTheme.accentDeep.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(SocialThread.name(participant, network: network)).font(.body.weight(unread > 0 ? .semibold : .medium)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(SocialTime.short(thread.text("last_message_at"))).font(.caption).foregroundStyle(.secondary)
                }
                if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Text(thread.text("last_message_preview", "No messages yet")).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                HStack(spacing: 6) {
                    Text(network)
                    if thread.text("kind") == "inmail" { Text("· InMail") }
                    if unread > 0 { Text("· \(unread) unread").foregroundStyle(WTheme.accentDeep) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

/// One conversation and reply box; a reply is frozen at confirmation and sent once under a `SocialRetry` key, clearing the composer only if unchanged.
struct SocialThread: View {
    @Environment(AppEnvironment.self) private var env
    let thread: WorkspaceDocument
    @State private var mode = "text"
    @State private var text = ""
    @State private var voice: WorkspaceDocument = [:]
    private var retry: SocialRetry {
        .shared("reply:\(id)", noun: "reply", place: "the messages in this conversation", owner: env.session.workspaceOwner)
    }
    /// `GET /social/conversations/:id`, fresher than the row this was opened from.
    @State private var detail: WorkspaceDocument?
    @State private var detailGone = false
    @State private var accountName = ""
    @State private var read: ReadState = .idle

    private enum ReadState: Equatable { case idle, marking, done, failed(String, retryable: Bool) }

    /// A reply ready to send: its exact bytes and how it is described when confirming.
    private struct Draft {
        let body: Data
        let summary: String
        let preview: String
        /// The sending account, recipient and linked contact it was written for.
        let account: String
        let recipient: String
        let contact: String
    }

    /// Who a conversation's participant is, as the server names them.
    static func recipient(_ participant: WorkspaceDocument) -> String {
        participant.firstText(["provider_id", "public_id", "profile_url", "handle"])
    }

    private var id: String { thread.recordID }
    private var path: String { "social/conversations/\(id)" }
    private var conversation: WorkspaceDocument { detail ?? thread }
    private var channel: String { conversation.text("channel", thread.text("channel")) }
    private var limit: Int { SocialChannelRules.messageMax[channel] ?? 8000 }
    private var scriptLimit: Int { SocialChannelRules.voiceScriptMax[channel] ?? 840 }

    static func name(_ participant: WorkspaceDocument, network: String) -> String {
        participant.firstText(["full_name", "public_id", "handle"], fallback: network.isEmpty ? "Social contact" : "\(network) contact")
    }

    /// The headline, or the handle when the name isn't already showing it.
    static func subtitle(_ participant: WorkspaceDocument) -> String {
        participant.firstText(participant.text("full_name").isEmpty ? ["headline"] : ["headline", "public_id", "handle"])
    }

    private var name: String { Self.name(conversation.object("participant"), network: channel.workspaceLabel) }

    /// The reply on screen in the server's shape, or nil while it isn't one the server accepts.
    private var draft: Draft? {
        let fields: WorkspaceDocument
        let summary: String
        let preview: String
        if mode == "text" || !SocialChannelRules.voiceReplies(channel) {
            let body = text.trimmedField
            guard !body.isEmpty, body.socialLength <= limit else { return nil }
            fields = ["body": .string(body)]
            preview = body
            summary = "Your reply to \(name)"
        } else {
            switch voice.text("mode") {
            case "written":
                let script = voice.text("script").trimmedField
                guard !script.isEmpty, script.socialLength <= scriptLimit else { return nil }
                fields = ["voice": .object(["mode": .string("written"), "script": .string(script)])]
                preview = "Voice note from a script: " + script
            case "recording":
                let audio = voice.text("audio_id").trimmedField
                guard !audio.isEmpty else { return nil }
                fields = ["voice": .object(["mode": .string("recording"), "audio_id": .string(audio)])]
                preview = "Recorded voice note (\(voice.int("duration_seconds")) s)"
            default:
                return nil
            }
            summary = "Your voice note to \(name)"
        }
        // Only once the conversation itself was read: the list row alone never names a recipient for a send.
        guard detail?.recordID == id, let body = try? SendAttempt.encode(fields) else { return nil }
        return Draft(body: body, summary: summary, preview: String(preview.prefix(160)),
                     account: conversation.text("account_id"), recipient: Self.recipient(conversation.object("participant")),
                     contact: conversation.text("contact_id"))
    }

    var body: some View {
        WorkspaceScreen(name, .init("\(path)/messages", query: ["limit": "50"])) {
            header
        } content: { page, load in
            if !detailGone { composer(load) }
            Section {
                WorkspaceRows(page.rows, empty: "No messages yet.") { row in SocialMessageRow(message: row) }
            } header: {
                Text("Messages, newest first")
            }
        }
        .task(id: env.session.workspaceOwner) { await refreshDetail() }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in
            Task { await refreshDetail() }
        }
        .presenceResource(detailGone || id.isEmpty ? nil : "social:\(id)", action: text.isEmpty ? "viewing" : "replying")
        .onChange(of: mode) { voice = [:] }
    }

    @ViewBuilder private var header: some View {
        let participant = conversation.object("participant")
        Section {
            if detailGone {
                Label("This conversation is no longer available. It may have been removed with its account.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.negative)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.headline)
                let line = Self.subtitle(participant)
                if !line.isEmpty { Text(line).font(.subheadline).foregroundStyle(.secondary) }
            }
            .accessibilityElement(children: .combine)
            LabeledContent("Network", value: channel.workspaceLabel + (conversation.text("kind") == "inmail" ? " · InMail" : ""))
            if !accountName.isEmpty { LabeledContent("Replies from", value: accountName) }
            if let url = SocialProfileURL.safe(participant.firstText(["profile_url"]), channel: channel) {
                Link(destination: url) { Label("Open profile on \(channel.workspaceLabel)", systemImage: "arrow.up.forward.square") }
                    .frame(minHeight: 44)
            }
            if !conversation.text("contact_id").isEmpty && env.session.can(.viewContacts) {
                NavigationLink("Open contact") { WorkspaceContact(id: conversation.text("contact_id")) }
            }
            switch read {
            case .failed(let reason, let retryable):
                VStack(alignment: .leading, spacing: 6) {
                    Text("Couldn't mark this conversation as read. \(reason)").font(.footnote).foregroundStyle(.secondary)
                    // No retry while paused, without the permission, or after a refusal a retry can't change.
                    if retryable, canMarkRead {
                        Button("Mark as read", systemImage: "envelope.open") { Task { await markRead() } }
                            .buttonStyle(.borderless).frame(minHeight: 44)
                    }
                }
            case .marking:
                Label("Marking as read", systemImage: "envelope.open").font(.footnote).foregroundStyle(.secondary)
            case .idle, .done:
                EmptyView()
            }
        }
    }

    @ViewBuilder private func composer(_ load: WorkspaceLoad) -> some View {
        if env.session.canAct(.accessUnibox) {
            let current = draft
            // The tap the send button stands for: this draft, against the kept reply as it is now.
            let tap = current.flatMap { retry.dispatch("\(path)/messages", body: $0.body) }
            Section {
                if let banner = retry.banner {
                    Label(banner, systemImage: "exclamationmark.arrow.circlepath").font(.footnote).foregroundStyle(WTheme.negative)
                    Button("Check the conversation", systemImage: "arrow.clockwise") { load.reload() }
                        .buttonStyle(.borderless).frame(minHeight: 44)
                }
                if SocialChannelRules.voiceReplies(channel) {
                    Picker("Message", selection: $mode) {
                        Text("Text").tag("text")
                        Text("Voice note").tag("voice")
                    }.pickerStyle(.segmented)
                }
                if mode == "text" || !SocialChannelRules.voiceReplies(channel) {
                    TextField("Write a reply", text: $text, axis: .vertical).lineLimit(3...12)
                    let count = text.trimmedField.socialLength
                    Text("\(count) / \(limit)").font(.caption.monospacedDigit())
                        .foregroundStyle(count > limit ? WTheme.negative : .secondary)
                        .accessibilityLabel("\(count) of \(limit) characters")
                } else {
                    SocialVoiceFields(data: $voice, channel: channel)
                }
                send(current, tap: tap, load: load).disabled(current == nil || tap == nil || retry.running)
            } header: { Text("Reply") } footer: {
                Text("Replies go out from the connected account, under \(channel.workspaceLabel)'s own rules.")
            }
        } else {
            Section {
                Text("Replying needs the Access unibox permission for this conversation.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    /// The confirmation and the send both use the draft fixed here, not the composer as it is when the answer comes back.
    private func send(_ frozen: Draft?, tap: KeptAttempt.Dispatch?, load: WorkspaceLoad) -> some View {
        let network = channel.workspaceLabel
        let via = accountName.isEmpty ? "" : " from \(accountName)"
        let replays = tap?.replays == true, startsOver = tap?.startsOver == true
        let message = replays
            ? "Ask the server how the earlier reply to \(name) ended? It is the same reply under its original key, so while the server still remembers it, it answers with that attempt."
            : (startsOver ? "The last reply may already have been delivered to \(name). Check the messages first so they don't receive it twice. Send this as a new reply anyway?\n\n" : "Send this to \(name) on \(network)\(via)?\n\n")
                + "“\(frozen?.preview ?? "")”"
        let title = replays ? "Try again unchanged" : startsOver ? "Send as a new reply" : "Send"
        let retry = retry, api = env.api, session = env.session, path = path, id = id
        return WorkspaceButton(title, symbol: "paperplane", destructive: startsOver, confirmation: message) {
            guard let frozen, let tap else { return }
            guard session.canAct(.accessUnibox) else {
                throw WorkspaceIssue("Your access changed, so nothing was sent.")
            }
            // A sent reply answers 201 with its message; an empty or unreadable success proves nothing.
            _ = try await retry.post(api, tap, summary: frozen.summary, accept: { !$0.record.recordID.isEmpty }) {
                // The reply goes only to the conversation, recipient and account it was written for.
                let fresh: WorkspaceDocument
                do {
                    fresh = try await api.get(path)
                } catch let APIError.server(status, _) where status == 404 {
                    throw WorkspaceIssue("This conversation is no longer available, so nothing was sent.")
                }
                guard fresh.recordID == id, !frozen.recipient.isEmpty, fresh.text("account_id") == frozen.account,
                      fresh.text("contact_id") == frozen.contact,
                      Self.recipient(fresh.object("participant")) == frozen.recipient else {
                    throw WorkspaceIssue("This conversation's recipient or sending account changed, so nothing was sent. Review the reply again.")
                }
                guard session.canAct(.accessUnibox) else { throw WorkspaceIssue("Your access changed, so nothing was sent.") }
            }
            // Clear only what was sent; anything typed or chosen meanwhile stays.
            if draft?.body == frozen.body {
                text = ""
                voice = [:]
                mode = "text"
            }
            load.reload()
        }
    }

    private func refreshDetail() async {
        guard let owner = env.session.workspaceOwner, !id.isEmpty else { return }
        do {
            let fresh: WorkspaceDocument = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get(path) }
            guard !Task.isCancelled, env.session.workspaceOwner == owner else { return }
            // Only this exact conversation names the recipient and sender a reply uses.
            guard fresh.recordID == id else {
                detail = nil
                accountName = ""
                return
            }
            if fresh.text("account_id") != detail?.text("account_id") { accountName = "" }
            detail = fresh
            detailGone = false
        } catch let APIError.server(status, _) where status == 404 {
            guard env.session.workspaceOwner == owner else { return }
            detailGone = true
        } catch {
            // The row this was opened from stays on screen; the messages read reports its own failure.
        }
        guard env.session.workspaceOwner == owner else { return }
        await loadAccountName(owner)
        if conversation.int("unread_count") > 0, read == .idle { await markRead() }
    }

    /// The sending account's name, for members who may read accounts.
    private func loadAccountName(_ owner: WorkspaceOwner) async {
        let account = conversation.text("account_id")
        guard accountName.isEmpty, !account.isEmpty, env.session.can(.manageEmails) else { return }
        let row = try? await WorkspaceContext.$owner.withValue(owner) { () async throws -> WorkspaceDocument in
            try await env.api.get("social/accounts/\(account)")
        }
        guard let row, env.session.workspaceOwner == owner, row.recordID == account, conversation.text("account_id") == account else { return }
        accountName = row.displayTitle
    }

    /// Marking read on open is an Access unibox write (in scope, reseller not paused); unread refreshes only on success and never touches the reply.
    private var canMarkRead: Bool { env.session.canAct(.accessUnibox) }

    private func markRead() async {
        guard let owner = env.session.workspaceOwner, canMarkRead, read != .marking else { return }
        let target = path
        read = .marking
        do {
            _ = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.change(.post, "\(target)/read") }
            // Read state is set only for the confirmed thread in the same workspace.
            guard env.session.workspaceOwner == owner, target == path else { read = .idle; return }
            read = .done
            NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
        } catch is CancellationError {
            read = .idle
        } catch {
            guard env.session.workspaceOwner == owner, target == path else { read = .idle; return }
            let code = (error as? APIError)?.code
            env.session.notePartnerRefusal(code, in: owner.orgID)
            var definitive = false
            if case let APIError.server(status, _) = error { definitive = status == 403 || status == 404 }
            if code == "organization_suspended" || code == "organization_cancelled" {
                read = .failed(String(localized: "This workspace is paused by its reseller."), retryable: false)
            } else {
                read = .failed(error.localizedDescription, retryable: !definitive)
            }
        }
    }
}

private struct SocialMessageRow: View {
    let message: WorkspaceDocument

    private static let kinds = ["inmail": "InMail", "invite_note": "Invitation note", "voice_note": "Voice note"]

    var body: some View {
        let outbound = message.text("direction") == "outbound"
        let status = message.text("status")
        let kind = Self.kinds[message.text("kind")]
        VStack(alignment: outbound ? .trailing : .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(outbound ? "You" : "Them")
                if let kind { Text("· \(kind)") }
                Text("· " + SocialTime.short(message.text("sent_at", message.text("created_at"))))
            }
            .font(.caption).foregroundStyle(.secondary)
            Text(message.text("body").isEmpty ? (kind ?? "Message without text") : message.text("body"))
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(outbound ? WTheme.accentDeep.opacity(0.12) : Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: .infinity, alignment: outbound ? .trailing : .leading)
            switch status {
            case "failed": Label("Not delivered", systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(WTheme.negative)
            case "pending": Label("Sending", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
            default: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: outbound ? .trailing : .leading)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

enum SocialTime {
    /// A server timestamp as a short local date and time; the raw value when it isn't one.
    static func short(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = fractional.date(from: raw) ?? plain.date(from: raw) else { return raw }
        return Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
    }
}

enum SocialProfileURL {
    private static let hosts = ["linkedin": ["linkedin.com"], "instagram": ["instagram.com"], "facebook": ["facebook.com", "fb.com"],
                                "telegram": ["t.me", "telegram.me"], "whatsapp": ["wa.me", "whatsapp.com"]]

    /// An https profile address on the network's own domain, with no credentials; anything else stays unopenable.
    static func safe(_ raw: String, channel: String) -> URL? {
        guard let url = URL(string: raw.trimmedField), url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host()?.lowercased(), let allowed = hosts[channel],
              allowed.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        return url
    }
}

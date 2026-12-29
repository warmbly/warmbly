import SwiftUI

/// Read-only conversations across readable clients, newest first; opening leaves it unread, replies happen per client.
struct AgencyInboxView: View {
    let store: AgencyStore
    @State private var clients: [String] = []
    @State private var unread = false
    @State private var needsReply = false
    @State private var positive = false
    @State private var search = ""
    @State private var term = ""

    private var query: WorkspaceQuery {
        var params = ["limit": "50"]
        // A client that left the agency, or one whose inbox is no longer readable, is never sent as a filter.
        let readable = Set(store.inboxClients.map(\.id))
        let chosen = clients.filter { readable.contains($0) }
        if !chosen.isEmpty { params["client"] = chosen.joined(separator: ",") }
        if unread { params["unread"] = "true" }
        if needsReply { params["needs_reply"] = "true" }
        if positive { params["positive"] = "true" }
        if !term.isEmpty { params["q"] = term }
        return WorkspaceQuery("agency/\(store.agencyID)/inbox", query: params)
    }

    private var filtered: Bool { !clients.isEmpty || unread || needsReply || positive || !term.isEmpty }

    var body: some View {
        WorkspaceScreen("Agency inbox", query) {
            Section {
                AgencyClientFilter(title: "Clients", options: store.inboxClients, selected: $clients)
                Toggle("Unread", isOn: $unread)
                Toggle("Needs a reply", isOn: $needsReply)
                Toggle("Positive", isOn: $positive)
            } footer: {
                Text("Clients appear here when your access in their workspace includes its inbox. Where you see only some mailboxes, only their mail is listed.")
            }
        } content: { page, _ in
            Section {
                if page.rows.isEmpty {
                    Text(filtered ? "No conversation matches these filters." : "No conversations yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(WorkspaceKeyedRow.key(page.rows)) { item in
                    let thread = item.row
                    NavigationLink {
                        AgencyThreadView(store: store, orgID: thread.text("organization_id"),
                                         threadID: thread.text("thread_id"), subject: thread.text("subject"))
                    } label: {
                        AgencyThreadRow(thread: thread, client: store.clientName(thread.text("organization_id")))
                    }
                }
            }
        }
        .agencySearch($search, settled: $term, prompt: "Search conversations")
    }
}

private struct AgencyThreadRow: View {
    let thread: WorkspaceDocument
    let client: String

    var body: some View {
        let unread = thread.flag("has_unread") || !thread.flag("seen", true)
        let count = thread.int("message_count")
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(unread ? WTheme.accent : .clear)
                .frame(width: 8, height: 8)
                .padding(.top, 7)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(AgencyOps.sender(thread.strings("from_addr").first))
                        .font(unread ? .body.weight(.semibold) : .body)
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    if count > 1 {
                        Text(count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
                    }
                    Spacer()
                    Text(AgencyOps.when(thread, "internal_date"))
                        .font(.caption).foregroundStyle(WTheme.inkSecondary)
                }
                Text(thread.text("subject", "(no subject)"))
                    .font(.subheadline.weight(unread ? .medium : .regular))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                Text(thread.text("snippet"))
                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(2)
                DevTag(text: client, color: WTheme.accentDeep)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityHint(unread ? "Unread" : "")
    }
}

/// One client conversation, read only. Messages stay unread in the client's inbox.
struct AgencyThreadView: View {
    let store: AgencyStore
    let orgID: String
    let threadID: String
    let subject: String

    var body: some View {
        WorkspaceScreen("Conversation", WorkspaceQuery("agency/\(store.agencyID)/inbox/thread",
                                                       query: ["organization_id": orgID, "thread_id": threadID])) {
            Section {
                Text(subject.isEmpty ? "(no subject)" : subject).font(.headline).foregroundStyle(WTheme.ink)
                LabeledContent("Client", value: store.clientName(orgID))
                if let key = AppLinkParser.threadKey(threadID), AppLinkParser.uuid(orgID) != nil {
                    // Opens the conversation in the client's own inbox, asking before any switch; nothing is sent from here.
                    AppLinkButton(.thread(key: key), in: orgID, workspaceName: store.clientName(orgID)) {
                        Label("Reply in \(store.clientName(orgID))’s inbox", systemImage: "arrowshape.turn.up.left")
                    }
                }
            } footer: {
                Text("Reading here doesn’t mark anything as read. To reply, label or move this conversation, open it in the client’s own workspace.")
            }
        } content: { page, _ in
            Section("Messages") {
                if page.rows.isEmpty {
                    Text("No messages you can read in this conversation.").foregroundStyle(.secondary)
                }
                ForEach(WorkspaceKeyedRow.key(page.rows)) { item in
                    let message = item.row
                    NavigationLink {
                        AgencyMessageView(store: store, orgID: orgID, messageID: message.recordID, preview: message)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(AgencyOps.sender(message.strings("from_addr").first))
                                    .font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(1)
                                Spacer()
                                Text(message.devStamp("internal_date", "")).font(.caption).foregroundStyle(WTheme.inkSecondary)
                            }
                            if !message.strings("to_addr").isEmpty {
                                Text("To " + message.strings("to_addr").joined(separator: ", "))
                                    .font(.caption).foregroundStyle(WTheme.inkSecondary).lineLimit(1)
                            }
                            Text(message.text("snippet")).font(.subheadline).foregroundStyle(WTheme.inkSecondary).lineLimit(3)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
    }
}

/// One message body, read without marking it read.
struct AgencyMessageView: View {
    @Environment(AppEnvironment.self) private var env
    let store: AgencyStore
    let orgID: String
    let messageID: String
    let preview: WorkspaceDocument
    @State private var message: WorkspaceDocument?
    @State private var issue: String?
    @State private var height: CGFloat = 120
    @State private var revision = 0

    var body: some View {
        List {
            Section {
                let shown = message ?? preview
                Text(shown.text("subject", "(no subject)")).font(.headline).foregroundStyle(WTheme.ink)
                address("From", shown.strings("from").isEmpty ? shown.strings("from_addr") : shown.strings("from"))
                address("To", shown.strings("to").isEmpty ? shown.strings("to_addr") : shown.strings("to"))
                address("Cc", shown.strings("cc"))
                if let date = shown.devDate("date") ?? shown.devDate("internal_date") {
                    LabeledContent("Date", value: date.formatted(date: .abbreviated, time: .shortened))
                }
                LabeledContent("Client", value: store.clientName(orgID))
            }
            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { revision += 1 }
                }
            }
            if let message {
                if message.flag("body_truncated") {
                    Section {
                        Label("Only a preview of this message could be read.", systemImage: "text.badge.xmark")
                            .foregroundStyle(WTheme.warning)
                    }
                }
                Section {
                    // A client's mail: remote images wait for "Load images" on this message.
                    MailMessageBody(messageKey: "\(orgID)/\(messageID)",
                                    html: message.text("body_html").isEmpty ? nil : message.text("body_html"),
                                    plain: message.text("body_plain"), height: $height)
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }
            } else if issue == nil {
                Section { ProgressView().frame(maxWidth: .infinity) }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Message")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: revision) { await load() }
    }

    @ViewBuilder private func address(_ label: String, _ values: [String]) -> some View {
        if !values.isEmpty {
            LabeledContent(label) {
                Text(values.joined(separator: ", ")).multilineTextAlignment(.trailing).textSelection(.enabled)
            }
        }
    }

    private func load() async {
        issue = nil
        do {
            let value: WorkspaceValue = try await env.api.get("agency/\(store.agencyID)/inbox/messages/\(messageID)",
                                                              query: ["organization_id": orgID])
            message = value.record
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}

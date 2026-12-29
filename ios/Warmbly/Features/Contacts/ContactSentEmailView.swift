import SwiftUI

/// The sending mailbox's copy of one send (GET /contacts/:id/emails/:task_id), read on tap, never cached past the sheet or marking anything read.
struct ContactSentEmailSheet: View {
    @Environment(\.dismiss) private var dismiss
    let contactID: String
    let email: ContactEmailActivity

    var body: some View {
        NavigationStack {
            ContactSentEmailView(contactID: contactID, email: email)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationSizing(.page)
    }
}

struct ContactSentEmailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(WorkspaceStatusStore.self) private var status: WorkspaceStatusStore?
    let contactID: String
    let email: ContactEmailActivity

    private enum Phase: Equatable {
        case loading
        case loaded(ContactSentCopy)
        /// Not this member's to read (role, scope or plan); retrying will not change it.
        case refused(String)
        /// The Sent copy has not synced, or the mailbox no longer holds it.
        case missing
        case failed(String)
    }

    @State private var phase = Phase.loading
    /// The load key `phase` was produced under; anything else on screen shows as loading.
    @State private var phaseKey = ""
    @State private var attempt = 0
    @State private var generation = 0
    @State private var bodyHeight: CGFloat = 120

    private var gate: ContactAccess.SentCopyGate { ContactAccess.sentCopyGate(env.session, status) }

    /// The contact and task as the route accepts them, or nil when either is malformed.
    private var target: (contact: String, task: String)? {
        guard let contact = AppLinkParser.uuid(contactID), let task = AppLinkParser.uuid(email.taskID) else { return nil }
        return (contact, task)
    }

    /// A different member, workspace, server, role, scope, plan gate or row starts over and asks again.
    private var loadKey: String {
        [ContactAccess.sentCopyScope(env.session), contactID, email.taskID, email.emailAccountID ?? "",
         String(describing: gate), String(attempt)]
            .joined(separator: "|")
    }

    private var shown: Phase { phaseKey == loadKey ? phase : .loading }

    private var messageKey: String { "contact/\(contactID)/sent/\(email.taskID)" }

    var body: some View {
        List {
            summary
            if let refusal = gate.refusal {
                refusedSection(refusal, symbol: gate == .plan ? "tray.slash" : "lock")
            } else if target == nil {
                refusedSection("There's no saved message linked to this send.", symbol: "tray")
            } else {
                switch shown {
                case .loading:
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading the sent email")
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                    }
                case let .loaded(copy):
                    loaded(copy)
                case let .refused(message):
                    refusedSection(message)
                case .missing:
                    retrySection("The Sent copy hasn’t synced or is no longer available.", symbol: "tray")
                case let .failed(message):
                    retrySection(message, symbol: "exclamationmark.triangle")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(WTheme.groupedPage)
        .navigationTitle("Sent email")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: loadKey) { await load() }
    }

    // MARK: Sections

    /// What the activity row already knew, so the sheet says which send it is before the copy arrives.
    private var summary: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(subjectText)
                    .font(.headline)
                    .foregroundStyle(WTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                let context = [email.emailAccountEmail, email.campaignName, email.stepName]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !context.isEmpty {
                    Text(context)
                        .font(.subheadline)
                        .foregroundStyle(WTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let sent = sentDate {
                    Text(sent.formatted(date: .abbreviated, time: .shortened))
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkTertiary)
                }
            }
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
        }
    }

    private var subjectText: String {
        if case let .loaded(copy) = shown, let subject = copy.subject, !subject.isEmpty { return subject }
        if let subject = email.subject, !subject.isEmpty { return subject }
        return "(No subject)"
    }

    private var sentDate: Date? {
        if case let .loaded(copy) = shown, let date = copy.date { return date }
        return email.sentAt
    }

    @ViewBuilder
    private func loaded(_ copy: ContactSentCopy) -> some View {
        Section {
            addressRow("From", copy.from)
            addressRow("To", copy.to)
            addressRow("Cc", copy.cc)
            addressRow("Bcc", copy.bcc)
        }
        if copy.bodyTruncated {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        copy.hasBody
                            ? "Only a preview is available. The full message couldn’t be loaded."
                            : "The full message couldn’t be loaded.",
                        systemImage: "text.badge.xmark"
                    )
                    .foregroundStyle(WTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    Button("Try again") { attempt += 1 }
                        .font(.subheadline.weight(.medium))
                }
            }
        }
        if copy.hasBody {
            Section {
                MailMessageBody(
                    messageKey: messageKey,
                    html: (copy.bodyHTML ?? "").isEmpty ? nil : copy.bodyHTML,
                    plain: copy.bodyPlain,
                    sentCopy: true,
                    height: $bodyHeight
                )
                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
            } footer: {
                Text("Remote images and links wait for your OK, so viewing this copy doesn’t count as an open or a click.")
            }
        } else if !copy.bodyTruncated {
            Section {
                Text("This email has no body.")
                    .foregroundStyle(WTheme.inkSecondary)
            }
        }
    }

    @ViewBuilder
    private func addressRow(_ label: String, _ values: [String]) -> some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(WTheme.inkTertiary)
                Text(values.joined(separator: ", "))
                    .font(.subheadline)
                    .foregroundStyle(WTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func refusedSection(_ message: String, symbol: String = "lock") -> some View {
        Section {
            Label(message, systemImage: symbol)
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func retrySection(_ message: String, symbol: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label(message, systemImage: symbol)
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try again") { attempt += 1 }
                    .font(.subheadline.weight(.medium))
            }
        }
    }

    // MARK: Load

    /// One tap's read. Only the newest read, still under the scope, gate and row it began with, may change what's shown.
    private func load() async {
        generation += 1
        let mine = generation
        let key = loadKey
        phaseKey = key
        phase = .loading
        func settle(_ next: Phase) {
            guard mine == generation, key == loadKey else { return }
            phase = next
        }
        guard gate == .open, let target else { return }
        guard let scope = await UniboxActionScope.current(env) else {
            settle(.failed("Couldn’t load the sent email because the workspace changed."))
            return
        }
        let mailbox = email.emailAccountID
        do {
            let copy: ContactSentCopy = try await scope.run {
                try await env.api.get("contacts/\(target.contact)/emails/\(target.task)")
            }
            guard !Task.isCancelled else { return }
            guard await scope.isCurrent(env) else {
                settle(.failed("Couldn’t load the sent email because the workspace changed."))
                return
            }
            guard copy.belongs(to: mailbox) else {
                settle(.failed("The saved copy didn’t match this send, so it isn’t shown."))
                return
            }
            settle(.loaded(copy))
        } catch {
            guard !Task.isCancelled else { return }
            if ContactAccess.isAbandoned(error) {
                settle(.failed("Couldn’t load the sent email because the workspace changed."))
                return
            }
            guard await scope.isCurrent(env) else {
                settle(.failed("Couldn’t load the sent email because the workspace changed."))
                return
            }
            if case let APIError.server(status, payload) = error {
                switch status {
                case 403:
                    settle(.refused(payload?.message ?? ContactAccess.SentCopyGate.permission.refusal ?? ""))
                    return
                case 404:
                    settle(.missing)
                    return
                default:
                    break
                }
            }
            settle(.failed("Couldn’t load the sent email. \(error.localizedDescription)"))
        }
    }
}

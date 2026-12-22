import SwiftUI
import UIKit

// Explicit-save edit sheets for mailbox detail, each saving through WorkspaceEditor (retried on fresh sign-in, dropped on switch).

private struct MailboxSheetCancel: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
        }
    }
}

extension View {
    /// Cancel toolbar for the mailbox edit sheets; dismisses without saving.
    func mailboxSheetCancel() -> some View { modifier(MailboxSheetCancel()) }
}

// MARK: - Signature

/// One mailbox's signature; HTML, plain alternative and source mode are saved as edited, never converted.
struct MailboxSignatureSheet: View {
    let store: MailboxDetailStore

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var html = ""
    @State private var plain = ""
    @State private var code = false
    @State private var seeded = false
    @State private var confirmDiscard = false

    private var changed: Bool {
        seeded && (html != (store.account.signatureHTML ?? "") || plain != (store.account.signaturePlain ?? "")
            || code != (store.account.signatureCode ?? false))
    }

    private var withinLimits: Bool {
        html.unicodeScalars.count <= MailboxSignatureLimits.html && plain.unicodeScalars.count <= MailboxSignatureLimits.plain
    }

    var body: some View {
        NavigationStack {
            WorkspaceEditor("Signature", valid: changed && withinLimits, save: save) {
                Section {
                    if seeded {
                        NativeEmailEditor(
                            plain: $plain, html: $html, code: $code, title: "Signature", kind: .signature, style: .inline,
                            htmlLimit: MailboxSignatureLimits.html, plainLimit: MailboxSignatureLimits.plain
                        )
                    }
                } footer: {
                    Text(withinLimits
                         ? "Added under the body of campaign steps, replies and new emails when the signature is on."
                         : "This signature is longer than a mailbox can store. Shorten it in the full editor.")
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if changed { confirmDiscard = true } else { dismiss() } }
                }
            }
            .confirmationDialog("Discard your changes to this signature?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard changes", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(changed)
        .onAppear {
            guard !seeded else { return }
            html = store.account.signatureHTML ?? ""
            plain = store.account.signaturePlain ?? ""
            code = store.account.signatureCode ?? false
            seeded = true
        }
    }

    private func save() async throws {
        try await store.patch(env.api, MailboxUpdateBody(signaturePlain: plain, signatureHTML: html, signatureCode: code))
    }
}

/// `config.SignatureHTMLMax` and `config.SignaturePlainMax`, counted in code points as the server does.
enum MailboxSignatureLimits {
    static let html = 20_000
    static let plain = 10_000
}

// MARK: - Signature for many mailboxes

/// Sender fields a signature written once is filled with per mailbox, as `internal/tasks/template_sender.go` renders them.
enum MailboxSignatureTemplate {
    struct Sender {
        var firstName: String
        var lastName: String
        var name: String
        var email: String
        var named: Bool
    }

    static func sender(_ account: EmailAccount) -> Sender {
        let words = (account.name ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
        let alias = account.sendAsEmail?.trimmingCharacters(in: .whitespaces) ?? ""
        return Sender(firstName: words.first ?? "", lastName: words.dropFirst().joined(separator: " "), name: words.joined(separator: " "),
                      email: alias.isEmpty ? account.email.trimmingCharacters(in: .whitespaces) : alias, named: !words.isEmpty)
    }

    private static let field = try? NSRegularExpression(pattern: #"\{\{\s*\.Sender\.(FirstName|LastName|Name|Email)\s*\}\}"#)
    private static let anyToken = try? NSRegularExpression(pattern: #"\{\{[\s\S]*?\}\}"#)
    private static let nameField = try? NSRegularExpression(pattern: #"\{\{\s*\.Sender\.(FirstName|LastName|Name)\s*\}\}"#)

    static func resolve(_ template: String, _ sender: Sender, html: Bool) -> String {
        guard let field else { return template }
        let ns = template as NSString
        var out = ""
        var last = 0
        for match in field.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            let value: String
            switch ns.substring(with: match.range(at: 1)) {
            case "FirstName": value = sender.firstName
            case "LastName": value = sender.lastName
            case "Name": value = sender.name
            default: value = sender.email
            }
            out += html ? EmailHTMLText.escape(value).replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;") : value
            last = NSMaxRange(match.range)
        }
        return out + ns.substring(from: last)
    }

    /// One mailbox's finished signature: the HTML filled in, and the plain text generated from it or filled on its own.
    static func fill(html: String, plain: String, follows: Bool, for account: EmailAccount) -> (html: String, plain: String) {
        let sender = sender(account)
        let filled = resolve(html, sender, html: true)
        return (filled, follows ? EmailPlainText.from(html: filled) : resolve(plain, sender, html: false))
    }

    /// Template tokens a signature cannot fill, such as a contact field; they are sent as written.
    static func unknownTokens(_ template: String) -> [String] {
        guard let anyToken, let field else { return [] }
        let ns = template as NSString
        var out: [String] = []
        for match in anyToken.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
            let token = ns.substring(with: match.range)
            let whole = NSRange(location: 0, length: (token as NSString).length)
            if field.firstMatch(in: token, range: whole)?.range != whole, !out.contains(token) { out.append(token) }
        }
        return out
    }

    static func usesName(_ template: String) -> Bool {
        nameField?.firstMatch(in: template, range: NSRange(location: 0, length: (template as NSString).length)) != nil
    }
}

/// Saves mailbox by mailbox, four at a time, and keeps what failed for a retry.
@MainActor @Observable
final class MailboxBulkSignatureRun {
    enum Phase { case form, running, done }

    struct Job: Sendable {
        let id: String
        let email: String
        let body: MailboxUpdateBody
    }

    struct Failure: Identifiable, Sendable {
        let id: String
        let email: String
        let reason: String
    }

    private(set) var phase = Phase.form
    private(set) var total = 0
    private(set) var done = 0
    private(set) var failures: [Failure] = []

    func run(_ api: APIClient, jobs: [Job], stillCurrent: @escaping @MainActor () -> Bool) async {
        phase = .running
        total = jobs.count
        done = 0
        failures = []
        var failed: [Failure] = []
        await withTaskGroup(of: Failure?.self) { group in
            var queue = jobs.makeIterator()
            func next() {
                guard let job = queue.next() else { return }
                group.addTask {
                    do {
                        let _: EmailAccount = try await api.patch("emails/\(job.id)", body: job.body)
                        return nil
                    } catch {
                        let reason = (error as? APIError)?.errorDescription ?? error.localizedDescription
                        return Failure(id: job.id, email: job.email, reason: reason)
                    }
                }
            }
            for _ in 0 ..< min(4, jobs.count) { next() }
            while let result = await group.next() {
                done += 1
                if let result { failed.append(result) }
                // A workspace switch stops the run; what was already sent stays saved.
                if stillCurrent() { next() }
            }
        }
        let unsent = jobs.count - done
        if unsent > 0 { failed.append(Failure(id: "", email: "\(unsent) mailbox\(unsent == 1 ? "" : "es")", reason: "Not saved: the workspace changed.")) }
        failures = failed
        phase = .done
    }
}

/// One signature filled per mailbox from sender fields and saved with a PATCH /emails/:id each, like the web's bulk dialog.
struct MailboxBulkSignatureSheet: View {
    let mailboxes: [EmailAccount]
    let finished: @MainActor () async -> Void

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var html = ""
    @State private var plain = ""
    @State private var code = false
    @State private var addToSends = true
    @State private var previewID: String?
    @State private var previewHeight: CGFloat = 120
    @State private var run = MailboxBulkSignatureRun()
    @State private var confirmReplace = false
    @State private var confirmDiscard = false
    @State private var org: String?

    private var follows: Bool {
        let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || EmailPlainText.from(html: html) == trimmed
    }

    private var replacing: Int {
        mailboxes.filter { !($0.signatureHTML ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !($0.signaturePlain ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    }

    private var unnamed: Int { mailboxes.filter { !MailboxSignatureTemplate.sender($0).named }.count }
    private var usesName: Bool { MailboxSignatureTemplate.usesName(html) || (!follows && MailboxSignatureTemplate.usesName(plain)) }
    private var unknown: [String] { MailboxSignatureTemplate.unknownTokens(follows ? html : html + "\n" + plain) }
    private var empty: Bool { html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var tooLong: Bool { html.unicodeScalars.count > MailboxSignatureLimits.html || plain.unicodeScalars.count > MailboxSignatureLimits.plain }
    private var dirty: Bool { run.phase == .form && (!empty || !addToSends) }
    private var canManage: Bool { env.session.canAct(.manageEmails) }

    private var issue: String? {
        if !canManage { return "Your role can't change mailboxes in this workspace." }
        if mailboxes.isEmpty { return "No mailboxes are selected." }
        if empty { return "Write a signature first." }
        if tooLong { return "The signature is longer than a mailbox can store." }
        return nil
    }

    private var preview: EmailAccount? { mailboxes.first { $0.id == previewID } ?? mailboxes.first }

    var body: some View {
        NavigationStack {
            Group {
                if run.phase == .form { form } else { progress }
            }
            .navigationTitle(mailboxes.count == 1 ? "Signature for 1 mailbox" : "Signature for \(mailboxes.count) mailboxes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
        }
        .interactiveDismissDisabled(dirty || run.phase == .running)
        .onAppear { if org == nil { org = env.session.currentOrgID } }
        .onChange(of: env.session.currentOrgID) { _, current in
            // Values filled in for another workspace's mailboxes must not be saved after a switch.
            if run.phase == .form, current != org { dismiss() }
        }
        .confirmationDialog(replaceTitle, isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Replace \(replacing == 1 ? "signature" : "signatures")", role: .destructive) { start(mailboxes) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(replacing == mailboxes.count
                 ? "Every selected mailbox already has a signature, and it is overwritten."
                 : "\(replacing) of the \(mailboxes.count) selected already \(replacing == 1 ? "has" : "have") a signature, and it is overwritten.")
        }
        .confirmationDialog("Discard this signature?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
    }

    private var replaceTitle: String {
        "Replace signatures on \(replacing) mailbox\(replacing == 1 ? "" : "es")?"
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if run.phase == .form {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { if dirty { confirmDiscard = true } else { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Apply") { apply() }.disabled(issue != nil)
            }
        } else {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }.disabled(run.phase == .running)
            }
        }
    }

    private var form: some View {
        Form {
            Section {
                NativeEmailEditor(
                    plain: $plain, html: $html, code: $code, title: "Signature", kind: .signature,
                    insertions: EmailEditorInsertion.senderFields,
                    htmlLimit: MailboxSignatureLimits.html, plainLimit: MailboxSignatureLimits.plain,
                    placeholder: "Write the signature once"
                )
            } header: {
                Text("Template")
            } footer: {
                Text("Sender fields are the same ones campaign emails use. Each mailbox gets its own values when you apply and stores the finished signature. Contact fields and spintax aren't filled in inside a signature.")
            }
            if !unknown.isEmpty {
                Section {
                    Label {
                        Text("Sent exactly as written: " + unknown.joined(separator: ", "))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    .font(.system(size: 14))
                }
            }
            Section {
                Toggle("Add signature to sends", isOn: $addToSends).tint(WTheme.accent)
            } footer: {
                Text("Appended to campaign mail and replies from every selected mailbox. Off stores the signature without adding it.")
            }
            if let preview {
                previewSection(preview)
            }
            Section {
                Text("Saves to \(mailboxes.count) mailbox\(mailboxes.count == 1 ? "" : "es").")
                if replacing > 0 {
                    Text("\(replacing) \(replacing == 1 ? "mailbox already has a signature" : "mailboxes already have a signature"), replaced when you apply.")
                }
                if unnamed > 0, usesName {
                    Text("\(unnamed) \(unnamed == 1 ? "mailbox has" : "mailboxes have") no sender name, so the name fields come out empty there.")
                        .foregroundStyle(.orange)
                }
                if let issue { Text(issue).foregroundStyle(.secondary) }
            }
            .font(.system(size: 14))
        }
    }

    @ViewBuilder
    private func previewSection(_ account: EmailAccount) -> some View {
        let sender = MailboxSignatureTemplate.sender(account)
        let filled = MailboxSignatureTemplate.fill(html: html, plain: plain, follows: follows, for: account)
        Section("Preview") {
            if mailboxes.count > 1 {
                Picker("Mailbox", selection: Binding(get: { account.id }, set: { previewID = $0 })) {
                    ForEach(mailboxes) { mailbox in
                        Text(MailboxSignatureTemplate.sender(mailbox).named ? "\(mailbox.name ?? "") · \(mailbox.email)" : "\(mailbox.email) (no name)")
                            .tag(mailbox.id)
                    }
                }
            }
            LabeledContent("Name", value: sender.name.isEmpty ? "empty" : sender.name)
            LabeledContent("Email", value: sender.email)
            if !sender.named {
                Text("This mailbox has no sender name, so the name fields come out empty. Set a sender name on the mailbox first.")
                    .font(.system(size: 13)).foregroundStyle(.orange)
            }
            if filled.html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, filled.plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Nothing to preview yet.").font(.system(size: 14)).foregroundStyle(.secondary)
            } else {
                UniboxWebView(html: filled.html.isEmpty ? nil : filled.html, plain: filled.plain, height: $previewHeight, isPreview: true)
                    .frame(height: max(previewHeight, 60))
            }
        }
    }

    private var progress: some View {
        Form {
            Section {
                ProgressView(value: Double(min(run.done, run.total)), total: Double(max(run.total, 1))) {
                    Text(run.phase == .running ? "Saving signatures…"
                         : "Saved to \(run.total - run.failures.count) of \(run.total) mailbox\(run.total == 1 ? "" : "es")")
                } currentValueLabel: {
                    Text("\(min(run.done, run.total)) / \(run.total)").monospacedDigit()
                }
                .tint(WTheme.accent)
            }
            if run.phase == .done, !run.failures.isEmpty {
                Section("Not updated") {
                    ForEach(run.failures) { failure in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(failure.email).font(.system(size: 15))
                            Text(failure.reason).font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                    }
                    let retryable = run.failures.filter { !$0.id.isEmpty }
                    if !retryable.isEmpty, env.session.currentOrgID == org {
                        Button("Retry \(retryable.count) mailbox\(retryable.count == 1 ? "" : "es")") {
                            let ids = Set(retryable.map(\.id))
                            start(mailboxes.filter { ids.contains($0.id) })
                        }
                    }
                }
            }
        }
    }

    private func apply() {
        guard issue == nil else { return }
        if replacing > 0 { confirmReplace = true } else { start(mailboxes) }
    }

    private func start(_ targets: [EmailAccount]) {
        guard env.session.currentOrgID == org else { return }
        let follows = follows
        let jobs = targets.map { account in
            let filled = MailboxSignatureTemplate.fill(html: html, plain: plain, follows: follows, for: account)
            return MailboxBulkSignatureRun.Job(id: account.id, email: account.email, body: MailboxUpdateBody(
                signaturePlain: filled.plain, signatureHTML: filled.html, signatureSync: addToSends, signatureCode: code
            ))
        }
        let chosenIn = org
        Task {
            await run.run(env.api, jobs: jobs) { env.session.currentOrgID == chosenIn }
            NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
            await finished()
        }
    }
}

// MARK: - Tracking domain

struct MailboxTrackingDomainSheet: View {
    let store: MailboxDetailStore
    let canManage: Bool

    @Environment(AppEnvironment.self) private var env
    @State private var domain = ""
    @State private var seeded = false
    @State private var verify = WorkspaceAction()

    private var tracking: MailboxTrackingDomain? { store.tracking }
    private var saved: String { tracking?.trackingDomain ?? store.account.trackingDomain ?? "" }

    var body: some View {
        NavigationStack {
            WorkspaceEditor("Tracking domain", valid: canManage && normalized != saved, save: save) {
                Section {
                    TextField("track.example.com", text: $domain)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(!canManage)
                } footer: {
                    Text("Links and the open pixel use this host instead of Warmbly's shared one. Leave empty to go back to the shared host.")
                }
                if let tracking, !saved.isEmpty {
                    Section("Status") {
                        StatusPill(text: statusLabel(tracking.status), tone: tracking.tone)
                        if let message = tracking.message, !message.isEmpty {
                            Text(message).font(.system(size: 14))
                        }
                        if let observed = tracking.observed, !observed.isEmpty {
                            LabeledContent("DNS returned", value: observed)
                        }
                        if canManage {
                            Button("Check DNS now") {
                                verify.run({ try await store.verifyTrackingDomain(env.api) }, in: env.session.currentOrgID)
                            }
                            .workspaceAction(verify)
                        }
                    }
                    Section("DNS records") {
                        if let target = tracking.cnameTarget, !target.isEmpty {
                            recordRow("CNAME", name: saved, value: target)
                        } else {
                            Text("This instance has no tracking host, so a custom domain cannot verify.")
                        }
                        if let name = tracking.txtName, let value = tracking.txtValue, !value.isEmpty {
                            recordRow("TXT", name: name, value: value)
                        }
                    }
                }
            }
            .mailboxSheetCancel()
        }
        .onAppear {
            guard !seeded else { return }
            domain = saved
            seeded = true
        }
    }

    private var normalized: String {
        domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func save() async throws {
        try await store.saveTrackingDomain(env.api, normalized)
    }

    private func statusLabel(_ status: String?) -> String {
        switch status {
        case "verified": "Verified"
        case "pending": "Waiting for DNS"
        case "not_found": "Record not found"
        case "wrong_target": "Points elsewhere"
        case "proof_missing": "Ownership record missing"
        case "lookup_error": "DNS lookup failed"
        case "no_target": "No tracking host"
        default: "Not set"
        }
    }

    private func recordRow(_ type: String, name: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(type).font(WFont.meta(11, weight: .medium)).foregroundStyle(WTheme.inkTertiary)
            Text(name).font(WFont.meta(12.5)).textSelection(.enabled)
            HStack {
                Text(value).font(WFont.meta(12.5)).foregroundStyle(WTheme.inkSecondary).textSelection(.enabled)
                Spacer()
                Button("Copy") { UIPasteboard.general.string = value }
                    .buttonStyle(.borderless)
            }
        }
    }
}

// MARK: - Warmup appeal

struct MailboxAppealSheet: View {
    let store: MailboxDetailStore

    @Environment(AppEnvironment.self) private var env
    @State private var reason = ""

    var body: some View {
        NavigationStack {
            WorkspaceEditor(
                "Appeal",
                submit: "Submit",
                valid: reason.trimmingCharacters(in: .whitespacesAndNewlines).count >= 10,
                save: { try await store.appeal(env.api, reason: reason.trimmingCharacters(in: .whitespacesAndNewlines)) }
            ) {
                Section {
                    TextEditor(text: $reason).frame(minHeight: 160)
                } header: {
                    Text("What changed")
                } footer: {
                    Text("Say what caused the block and what you fixed. A reviewer reads it; the block stays until they decide.")
                }
            }
            .mailboxSheetCancel()
        }
    }
}

// MARK: - Timezone

struct MailboxTimezoneSheet: View {
    let store: MailboxDetailStore

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var action = WorkspaceAction()

    private var zones: [String] {
        let all = TimeZone.knownTimeZoneIdentifiers
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? all : all.filter { $0.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row("", title: "Not set", subtitle: "Only the campaign's own window applies")
                    if query.isEmpty {
                        row(TimeZone.current.identifier, title: TimeZone.current.identifier, subtitle: "This device")
                    }
                }
                Section {
                    ForEach(zones, id: \.self) { zone in row(zone, title: zone, subtitle: nil) }
                }
            }
            .searchable(text: $query, prompt: "Search time zones")
            .navigationTitle("Mailbox timezone")
            .navigationBarTitleDisplayMode(.inline)
            .mailboxSheetCancel()
            .workspaceAction(action)
        }
    }

    private func row(_ zone: String, title: String, subtitle: String?) -> some View {
        Button {
            action.run({
                try await store.patch(env.api, MailboxUpdateBody(timezone: zone))
                dismiss()
            }, in: env.session.currentOrgID)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(WTheme.ink)
                    if let subtitle { Text(subtitle).font(.system(size: 12.5)).foregroundStyle(WTheme.inkTertiary) }
                }
                Spacer()
                if (store.account.timezone ?? "") == zone {
                    Image(systemName: "checkmark").foregroundStyle(WTheme.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Sending behaviour

struct MailboxBehaviorSheet: View {
    let store: MailboxDetailStore

    @Environment(AppEnvironment.self) private var env
    @State private var draft: MailboxSendingBehavior

    /// Monday-first, matching the profile's bit layout (bit 0 = Monday).
    private static let days = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    init(store: MailboxDetailStore) {
        self.store = store
        _draft = State(initialValue: store.behavior ?? MailboxSendingBehavior())
    }

    var body: some View {
        NavigationStack {
            WorkspaceEditor("Sending behaviour", valid: draft.problem == nil && draft != store.behavior, save: {
                try await store.saveBehavior(env.api, draft)
            }) {
                Section {
                    Toggle("Send like a person", isOn: $draft.enabled).tint(WTheme.accent)
                } footer: {
                    Text("Each day the mailbox rolls its own workday, volume and spacing from these ranges, in the mailbox's timezone.")
                }
                Section("Sending days") {
                    HStack(spacing: 6) {
                        ForEach(0..<7, id: \.self) { bit in
                            let on = draft.weekdays & (1 << bit) != 0
                            Button {
                                draft.weekdays ^= (1 << bit)
                            } label: {
                                Text(Self.days[bit])
                                    .font(WFont.meta(10.5, weight: .medium))
                                    .foregroundStyle(on ? WTheme.inkInverse : WTheme.inkSecondary)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 32)
                                    .background(on ? WTheme.ink : WTheme.raised, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                }
                Section("Workday") {
                    clock("Starts between", $draft.workStartMin, $draft.workStartMax)
                    clock("Finishes between", $draft.workEndMin, $draft.workEndMax)
                }
                Section("Lunch break") {
                    Toggle("Take a break", isOn: $draft.lunchEnabled).tint(WTheme.accent)
                    if draft.lunchEnabled {
                        clock("Starts between", $draft.lunchEarliest, $draft.lunchLatest)
                        count("Shortest break", $draft.lunchMinMinutes, 0...240, unit: "min", steps: [1, 5, 15])
                        count("Longest break", $draft.lunchMaxMinutes, 0...240, unit: "min", steps: [1, 5, 15])
                    }
                }
                Section("Volume") {
                    count("At least, daily", $draft.dailyLimitMin, 1...500, unit: "a day", steps: [1, 10, 50])
                    count("At most, daily", $draft.dailyLimitMax, 1...500, unit: "a day", steps: [1, 10, 50])
                    count("At least, hourly", $draft.hourlyLimitMin, 1...200, unit: "an hour", steps: [1, 10])
                    count("At most, hourly", $draft.hourlyLimitMax, 1...200, unit: "an hour", steps: [1, 10])
                }
                Section {
                    count("Shortest delay", $draft.gapMinSeconds, 30...86_400, unit: "seconds", format: PreciseInteger.duration, steps: [1, 30, 60, 3600])
                    count("Longest delay", $draft.gapMaxSeconds, 30...86_400, unit: "seconds", format: PreciseInteger.duration, steps: [1, 30, 60, 3600])
                } header: {
                    Text("Delay between emails")
                } footer: {
                    if let problem = draft.problem {
                        Text(problem).foregroundStyle(WTheme.negative)
                    }
                }
                Section {
                    Button("Reset to defaults") {
                        var reset = MailboxSendingBehavior()
                        reset.enabled = draft.enabled
                        draft = reset
                    }
                }
            }
            .mailboxSheetCancel()
        }
    }

    /// An exact whole number edited on its own; the pair rules stay in `draft.problem` so either end can move first.
    private func count(_ title: String, _ value: Binding<Int>, _ range: ClosedRange<Int>, unit: String,
                       format: ((Int) -> String)? = nil, steps: [Int]) -> some View {
        PreciseIntegerField(title: title, state: .whole(value.wrappedValue), range: range, unit: unit, format: format, steps: steps) {
            if let n = $0 { value.wrappedValue = n }
        }
    }

    private func clock(_ title: String, _ low: Binding<Int>, _ high: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary)
            HStack {
                DatePicker("", selection: minutesBinding(low), displayedComponents: .hourAndMinute).labelsHidden()
                Text("and").foregroundStyle(WTheme.inkTertiary)
                DatePicker("", selection: minutesBinding(high), displayedComponents: .hourAndMinute).labelsHidden()
            }
        }
    }

    private func minutesBinding(_ value: Binding<Int>) -> Binding<Date> {
        Binding(get: { MailboxClock.date(value.wrappedValue) }, set: { value.wrappedValue = MailboxClock.minutes($0) })
    }
}

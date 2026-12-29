import SwiftUI

/// `POST /emails/bulk/update` with only switched-on settings, as states so retries converge; a 0 Cloud can't take is left out.
struct MailboxBulkEditSheet: View {
    let accounts: [EmailAccount]
    /// Called on close with the ids not confirmed, so the selection keeps them.
    let finished: @MainActor ([String]) async -> Void
    /// Re-reads the list and answers the rows now loaded.
    let refresh: @MainActor () async -> MailboxListRead

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var setCap = false
    @State private var cap = 50
    @State private var setGap = false
    @State private var gapSeconds = 600
    @State private var setRamp = false
    @State private var base = 10
    @State private var increase = 1
    @State private var ceiling = 40
    @State private var setReply = false
    @State private var replyRate = 30
    @State private var setWindow = false
    @State private var start = 8 * 60
    @State private var end = 20 * 60
    @State private var setZone = false
    @State private var zone = TimeZone.current.identifier
    @State private var setSignature = false
    @State private var signatureOn = true

    @State private var run: MailboxBulkActionRun?
    @State private var binding: MailboxRunBinding?
    /// What the confirmation described: these changes, and the mailboxes left out with why.
    @State private var review: Review?
    @State private var reviewing = false
    @State private var confirming = false
    @State private var confirmDiscard = false
    @State private var issue: String?
    @State private var selfHosted: Bool??

    private struct Review: Equatable {
        var changes: WorkspaceDocument
        var skipped: [String: String]
    }

    private var count: Int { accounts.count }
    private var canManage: Bool { env.session.canAct(.manageEmails) }

    private var changes: WorkspaceDocument {
        var doc: WorkspaceDocument = [:]
        if setCap { doc["campaign_limit"] = .integer(cap) }
        if setGap { doc["min_wait_time"] = .integer(gapSeconds) }
        if setRamp {
            doc["warmup_base"] = .integer(base)
            doc["warmup_increase"] = .integer(increase)
            doc["warmup_max"] = .integer(ceiling)
        }
        if setReply { doc["warmup_reply_rate"] = .integer(replyRate) }
        if setWindow {
            doc["warmup_start_time"] = .string(MailboxClock.text(start))
            doc["warmup_end_time"] = .string(MailboxClock.text(end))
        }
        if setZone { doc["timezone"] = .string(zone) }
        if setSignature { doc["signature_sync"] = .bool(signatureOn) }
        return doc
    }

    private var problem: String? {
        if !canManage { return "Your role can't change mailboxes in this workspace." }
        if setRamp, ceiling < base { return "The maximum has to be at least the starting volume." }
        if setWindow, end <= start { return "The window has to end after it starts." }
        return nil
    }

    private var dirty: Bool { run == nil && !changes.isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                if let run {
                    MailboxBulkReport(run: run, binding: binding, canManage: canManage, refresh: refresh)
                } else {
                    editor
                }
            }
            .navigationTitle(run == nil ? "Edit \(MailboxBulkReport.count(count))" : "Edit mailboxes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
        }
        .interactiveDismissDisabled(dirty || run?.isRunning == true)
        .task {
            if binding == nil, let owner = env.session.workspaceOwner {
                binding = MailboxRunBinding(owner: owner, identity: await env.api.identity)
            }
        }
        .onDisappear { run?.abandon() }
        .onChange(of: env.session.workspaceOwner) { _, now in
            // Nothing chosen for one workspace is sent in another.
            if now != binding?.owner { run?.abandon(); dismiss() }
        }
        // An edit after the review asks again rather than sending what the confirmation didn't show.
        .onChange(of: changes) { _, _ in review = nil }
        .confirmationDialog("Apply to \(MailboxBulkReport.count(count - (review?.skipped.count ?? 0)))?",
                            isPresented: $confirming, titleVisibility: .visible, presenting: review) { reviewed in
            if reviewed.skipped.count < count {
                Button("Apply") { send(reviewed) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { reviewed in
            Text(confirmText(reviewed))
        }
        .confirmationDialog("Discard these changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { close() }
            Button("Keep editing", role: .cancel) {}
        }
        .sheet(isPresented: Binding(get: { run?.needsReauth == true }, set: { run?.needsReauth = $0 })) {
            ReauthSheet(reason: "Changing these mailboxes needs a recent sign-in.", actionTitle: "Confirm and continue") {
                if let binding { run?.resume(env.api, binding: binding, session: env.session) }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if run == nil {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { if dirty { confirmDiscard = true } else { close() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(reviewing ? "Checking…" : "Apply") { prepare() }
                    .disabled(changes.isEmpty || problem != nil || binding == nil || reviewing)
            }
        } else if run?.isRunning == true {
            ToolbarItem(placement: .cancellationAction) {
                Button("Stop") { run?.stop() }.disabled(run?.stopping == true)
            }
        } else {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { close() } }
        }
    }

    // MARK: Editor

    @ViewBuilder
    private var editor: some View {
        Section {
            Toggle("Daily campaign cap", isOn: $setCap).tint(WTheme.accent)
            if setCap {
                PreciseIntegerField(title: "Cap", state: .whole(cap), range: 0...5000, unit: "a day", steps: [1, 10, 100],
                                    note: "Shared ceiling across all campaigns for each mailbox. 0 stops cold sends from it.") {
                    if let n = $0 { cap = n }
                }
                if cap > 100 {
                    Text("Above 100 a day from one mailbox needs positive reputation signals and low complaints.")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            }
            Toggle("Minimum gap", isOn: $setGap).tint(WTheme.accent)
            if setGap {
                PreciseIntegerField(title: "Gap", state: .whole(gapSeconds), range: 0...86_400, unit: "seconds",
                                    format: PreciseInteger.duration, steps: [1, 30, 60, 3600],
                                    note: "Smallest delay between two sends from each mailbox. Sending behaviour, where it is on, draws its own delay instead.") {
                    if let n = $0 { gapSeconds = n }
                }
            }
        } header: {
            Text("Cold sending")
        }
        Section {
            Toggle("Ramp", isOn: $setRamp).tint(WTheme.accent)
            if setRamp {
                // The server takes 0 to 100 for each (validate.MailboxUpdate).
                PreciseIntegerField(title: "Start at", state: .whole(base), range: 1...100, unit: "a day", steps: [1, 5]) {
                    if let n = $0 { base = n }
                }
                PreciseIntegerField(title: "Add each day", state: .whole(increase), range: 0...100, unit: "a day", steps: [1, 5]) {
                    if let n = $0 { increase = n }
                }
                PreciseIntegerField(title: "Up to", state: .whole(ceiling), range: 1...100, unit: "a day", steps: [1, 5, 10]) {
                    if let n = $0 { ceiling = n }
                }
                Text("Setting the ramp switches these mailboxes to Manual volume.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            Toggle("Reply rate", isOn: $setReply).tint(WTheme.accent)
            if setReply {
                PreciseIntegerField(title: "Replies", state: .whole(replyRate), range: 0...100, unit: "%",
                                    format: MailboxWarmupStartSettings.replyLabel, steps: [1, 5, 10],
                                    shortcuts: MailboxWarmupStartSettings.replyShortcuts,
                                    note: "Anything from 1 to 49% aims at 50%; 0% turns replies off.") {
                    if let n = $0 { replyRate = n }
                }
            }
            Toggle("Sending window", isOn: $setWindow).tint(WTheme.accent)
            if setWindow {
                DatePicker("From", selection: clock($start), displayedComponents: .hourAndMinute)
                DatePicker("Until", selection: clock($end), displayedComponents: .hourAndMinute)
            }
        } header: {
            Text("Warmup")
        } footer: {
            if MailboxCloudZero.needsCheck(changes) {
                Text("Warmbly Cloud can't take 0 for a value that isn't 0 already. Mailboxes it warms are checked before you confirm, and any it would refuse are left as they are.")
            }
        }
        Section {
            Toggle("Timezone", isOn: $setZone).tint(WTheme.accent)
            if setZone {
                Picker("Zone", selection: $zone) {
                    ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.navigationLink)
            }
            Toggle("Signature", isOn: $setSignature).tint(WTheme.accent)
            if setSignature {
                Toggle("Add each mailbox's signature", isOn: $signatureOn).tint(WTheme.accent)
            }
        } header: {
            Text("Schedule and signature")
        } footer: {
            if let problem {
                Text(problem).foregroundStyle(WTheme.negative)
            } else if let issue {
                Text(issue).foregroundStyle(WTheme.negative)
            } else {
                Text("Bought and partner-attached mailboxes accept these settings too. Any mailbox that refuses one is listed after.")
            }
        }
    }

    private func clock(_ value: Binding<Int>) -> Binding<Date> {
        Binding(get: { MailboxClock.date(value.wrappedValue) }, set: { value.wrappedValue = MailboxClock.minutes($0) })
    }

    // MARK: Review and send

    /// The exact values the confirmation names.
    private func summary(_ doc: WorkspaceDocument) -> [String] {
        var out: [String] = []
        if let v = doc["campaign_limit"] { out.append("Campaign cap \(v.text) a day") }
        if let v = doc["min_wait_time"], let n = Int(v.text) { out.append("Minimum gap \(PreciseInteger.duration(n))") }
        if let b = doc["warmup_base"], let i = doc["warmup_increase"], let m = doc["warmup_max"] {
            out.append("Ramp \(b.text) a day, +\(i.text) a day, up to \(m.text) (Manual volume)")
        }
        if let v = doc["warmup_reply_rate"], let n = Int(v.text) { out.append("Replies \(MailboxWarmupStartSettings.replyLabel(n))") }
        if let s = doc["warmup_start_time"], let e = doc["warmup_end_time"] { out.append("Warmup \(s.text) to \(e.text)") }
        if let v = doc["timezone"] { out.append("Timezone \(v.text)") }
        if case .bool(let on)? = doc["signature_sync"] { out.append(on ? "Signature added" : "Signature not added") }
        return out
    }

    private func confirmText(_ reviewed: Review) -> String {
        var text = summary(reviewed.changes).joined(separator: ". ") + "."
        if !reviewed.skipped.isEmpty {
            text += " \(MailboxBulkReport.count(reviewed.skipped.count)) \(reviewed.skipped.count == 1 ? "is" : "are") left as \(reviewed.skipped.count == 1 ? "it is" : "they are"): Warmbly Cloud can't take 0 there, or its handling couldn't be confirmed."
        }
        return text
    }

    /// Checks Cloud handling when a 0 is involved, then asks with exactly what will be sent.
    private func prepare() {
        guard problem == nil, let binding, !reviewing else { return }
        let doc = changes
        issue = nil
        guard MailboxCloudZero.needsCheck(doc) else {
            review = Review(changes: doc, skipped: [:])
            confirming = true
            return
        }
        reviewing = true
        Task {
            defer { reviewing = false }
            let skipped = await leftOut(doc, binding: binding)
            // A change typed meanwhile, or another workspace, gets a fresh review.
            guard doc == changes, binding.owner == env.session.workspaceOwner else { return }
            review = Review(changes: doc, skipped: skipped)
            confirming = true
        }
    }

    private func leftOut(_ doc: WorkspaceDocument, binding: MailboxRunBinding) async -> [String: String] {
        if selfHosted == nil { selfHosted = .some(await StoreServer.selfHosted(env.api)) }
        let cloud = await MailboxBulkCloud.read(env.api, binding: binding, ids: accounts.map(\.id), selfHosted: selfHosted ?? nil)
        var out: [String: String] = [:]
        for account in accounts {
            if let why = MailboxCloudZero.refusal(doc, account: account, cloud: cloud) { out[account.id.lowercased()] = why }
        }
        return out
    }

    /// Reads Cloud handling again; a change since the review is shown instead of sent.
    private func send(_ reviewed: Review) {
        guard let binding, binding.owner == env.session.workspaceOwner, canManage, reviewed.changes == changes else { return }
        Task {
            if MailboxCloudZero.needsCheck(reviewed.changes) {
                reviewing = true
                let now = await leftOut(reviewed.changes, binding: binding)
                reviewing = false
                guard binding.owner == env.session.workspaceOwner, reviewed.changes == changes else { return }
                if now != reviewed.skipped {
                    issue = "Which mailboxes Warmbly Cloud warms changed since you reviewed, so nothing was sent. Apply again to review the new list."
                    review = nil
                    return
                }
            }
            let made = MailboxBulkActionRun(kind: .update(reviewed.changes), accounts: accounts, skipped: reviewed.skipped)
            run = made
            made.start(env.api, binding: binding, session: env.session)
        }
    }

    private func close() {
        let remaining = run?.remainingIDs
        dismiss()
        guard let remaining else { return }
        Task { await finished(remaining) }
    }
}

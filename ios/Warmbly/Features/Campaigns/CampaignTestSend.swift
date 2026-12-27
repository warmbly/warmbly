import SwiftUI

/// POST /campaigns/:id/test-email: one real email of a saved step to one address, only from a review read fresh for this context.
struct CampaignTestSendView: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    /// The step this was opened from; it is the one tested, checked against the version that screen showed.
    var stepID: String?
    var stepSavedAt: Date?

    @State private var context: Context?
    @State private var loadError: String?
    @State private var accountID = ""
    @State private var recipient = ""
    @State private var chosenStep = ""
    @State private var contactPick: WorkspaceDocument = [:]
    @State private var review: CampaignTestReview?
    @State private var reviewing = false
    @State private var reviewError: String?
    @State private var reviewGeneration = 0
    @State private var readingFiles = false
    @State private var action = WorkspaceAction()
    /// The key of the uncertain test each "I checked: start over" dialog was opened for.
    @State private var startOverKey: String?
    @State private var startOverInReviewKey: String?

    /// What the form chooses from, read for one member, workspace and access.
    private struct Context {
        let owner: WorkspaceOwner
        let access: String
        let steps: [CampaignTestStep]
        let senders: [CampaignTestSender]
        /// Mailboxes in the campaign's own sending pool, listed first.
        let pooled: Set<String>
        let sendersComplete: Bool
    }

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var record: CampaignTestSends? { CampaignTestSends.peek(campaignID, owner) }
    private var owner: WorkspaceOwner? { env.session.workspaceOwner }
    private var loadKey: String { "\(campaignID)|\(env.session.shellIdentity)" }

    private var contactID: String? {
        let id = contactPick.text("contact_id")
        return id.isEmpty || !env.session.can(.viewContacts) ? nil : id
    }

    private var inputs: CampaignTestInputs {
        CampaignTestInputs(campaignID: campaignID, accountID: accountID, recipient: recipient.trimmedField,
                           stepID: chosenStep, contactID: contactID)
    }

    private var openedStep: CampaignTestStep? {
        guard let stepID else { return nil }
        return context?.steps.first { $0.id == stepID }
    }

    /// Why the opened step can't be tested; nil when it can or none was opened.
    private var openedStepIssue: String? {
        guard let stepID, let context, chosenStep.isEmpty || chosenStep == stepID else { return nil }
        guard let step = context.steps.first(where: { $0.id == stepID }) else {
            return "The step you opened this from was deleted or is no longer an email, so it can't be tested."
        }
        if !step.matches(savedAt: stepSavedAt) {
            return "This step was saved again since you opened it. Go back and reopen it, so the test is the version you've read."
        }
        return nil
    }

    /// Why the review can't open yet, shown instead of a silently disabled button.
    private var issue: String? {
        guard let context else { return nil }
        if let openedStepIssue { return openedStepIssue }
        if context.steps.isEmpty { return "This campaign has no saved email step yet. Save one first." }
        if chosenStep.isEmpty { return "Choose the email step to send." }
        if context.senders.isEmpty { return "No mailbox in this workspace can send a test. Connect one under Mailboxes." }
        if accountID.isEmpty { return "Choose the mailbox to send from." }
        if recipient.trimmedField.isEmpty { return "Enter the address to send to." }
        if !CampaignTestAddress.valid(recipient) { return "Enter one valid email address." }
        if record?.sending == true { return "A test is on its way. Wait for it to finish." }
        return nil
    }

    var body: some View {
        Form {
            if !access.testSend {
                Section {
                    Label(denied, systemImage: "lock").foregroundStyle(WTheme.inkSecondary)
                }
            } else {
                statusSections
                if let loadError {
                    Section {
                        Label(loadError, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                        Button("Try again") { Task { await load() } }
                    }
                } else if let context {
                    formSections(context)
                } else {
                    Section { ProgressView().frame(maxWidth: .infinity) }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Send a test")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: loadKey) { await load() }
        .onChange(of: env.session.shellIdentity) {
            // A review read under other access or in another workspace approves nothing here.
            if !action.busy { review = nil }
            reviewGeneration += 1
            reviewing = false
            reviewError = nil
        }
        .onChange(of: inputs) { reviewError = nil }
        .sheet(item: $review) { item in reviewSheet(item) }
        .confirmationDialog("Start a new test?", isPresented: Self.asking($startOverKey), titleVisibility: .visible, presenting: startOverKey) { key in
            Button("I checked: start over", role: .destructive) {
                if record?.reconcile(key) != true { reviewError = Self.settledElsewhere }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Only continue if the earlier test did not arrive. A new test sends another real email.")
        }
    }

    private var denied: String {
        if access.restricted { return "Test emails aren't available with restricted access." }
        if !env.session.workspaceWritable { return "This workspace is paused by the partner that manages it, so tests can't be sent." }
        return "Sending a test needs permission to send campaigns in this workspace."
    }

    // MARK: Form

    @ViewBuilder private func formSections(_ context: Context) -> some View {
        Section {
            if let stepID {
                // An earlier uncertain test of another step, put back by "Review the same test again", shows as itself.
                if let step = context.steps.first(where: { $0.id == chosenStep }) ?? openedStep {
                    if step.id != stepID {
                        Text("This is the earlier test of another step.").font(.footnote).foregroundStyle(WTheme.warning)
                    }
                    LabeledContent("Step", value: "\(step.position). \(step.title)")
                    LabeledContent("Subject", value: step.subject.isEmpty ? "No subject" : step.subject)
                } else {
                    LabeledContent("Step", value: WorkspaceSource.removed)
                }
            } else if !context.steps.isEmpty {
                Picker("Step", selection: $chosenStep) {
                    Text("Choose").tag("")
                    ForEach(context.steps) { step in
                        Text("\(step.position). \(step.title)").tag(step.id)
                    }
                }
                .pickerStyle(.navigationLink)
                if let step = context.steps.first(where: { $0.id == chosenStep }) {
                    LabeledContent("Subject", value: step.subject.isEmpty ? "No subject" : step.subject)
                }
            }
            if env.session.can(.viewContacts) {
                WorkspaceSelection(title: "Fill fields from contact", source: .contacts, selected: $contactPick.singleID("contact_id"))
            }
        } header: {
            Text("Email")
        } footer: {
            Text(env.session.can(.viewContacts)
                 ? "The saved step is sent, never unsaved edits. Without a contact, fields use a sample contact."
                 : "The saved step is sent, never unsaved edits. Fields use a sample contact.")
        }
        Section {
            if context.senders.isEmpty {
                Text("No mailbox in this workspace can send a test.").foregroundStyle(WTheme.inkSecondary)
            } else {
                Picker("Send from", selection: $accountID) {
                    Text("Choose").tag("")
                    let pooled = context.senders.filter { context.pooled.contains($0.id) }
                    let others = context.senders.filter { !context.pooled.contains($0.id) }
                    if !pooled.isEmpty {
                        Section("In this campaign") { ForEach(pooled) { senderRow($0) } }
                    }
                    if !others.isEmpty {
                        Section(pooled.isEmpty ? "Mailboxes" : "Other mailboxes") { ForEach(others) { senderRow($0) } }
                    }
                }
                .pickerStyle(.navigationLink)
                if let sender = context.senders.first(where: { $0.id == accountID }), !sender.active {
                    Label("This mailbox is \(sender.status.workspaceLabel.lowercased()), so the send may be refused.", systemImage: "exclamationmark.triangle")
                        .font(.subheadline).foregroundStyle(WTheme.warning)
                }
            }
            TextField("Send to", text: $recipient)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(.emailAddress)
                .submitLabel(.done)
        } header: {
            Text("Delivery")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !context.sendersComplete { Text("Only the first mailboxes are listed.") }
                if !recipient.trimmedField.isEmpty && !CampaignTestAddress.valid(recipient) {
                    Text("Enter one valid email address.").foregroundStyle(WTheme.negative)
                } else if contactID != nil {
                    Text("The contact's fields fill in the copy, and that copy goes to the address above.")
                } else {
                    Text("A test goes to one address and doesn't count toward the campaign.")
                }
            }
        }
        Section {
            Button {
                Task { await buildReview() }
            } label: {
                HStack {
                    Label("Review test", systemImage: "checklist")
                    if reviewing { Spacer(); ProgressView() }
                }
                .frame(minHeight: 44)
            }
            .disabled(issue != nil || reviewing)
            if let issue { Text(issue).font(.subheadline).foregroundStyle(WTheme.warning) }
            if let reviewError { Text(reviewError).font(.subheadline).foregroundStyle(WTheme.negative) }
        } footer: {
            Text("Nothing is sent until you confirm on the next screen.")
        }
    }

    private func senderRow(_ sender: CampaignTestSender) -> some View {
        VStack(alignment: .leading) {
            Text(sender.email)
            if !sender.active { Text(sender.status.workspaceLabel).font(.caption).foregroundStyle(WTheme.warning) }
        }
        .tag(sender.id)
    }

    // MARK: Status

    @ViewBuilder private var statusSections: some View {
        if let record, record.sending {
            Section {
                HStack {
                    ProgressView()
                    Text("Sending the test to \(record.sendingTo ?? "the address you reviewed")…")
                }
            }
        } else if let record, let pending = record.pending, let pendingKey = record.pendingKey {
            let unknown = record.unknown
            Section {
                Label(unknown ? "This test may have gone out" : "This test may already be on its way", systemImage: "questionmark.circle")
                    .foregroundStyle(WTheme.warning)
                Text(unknown
                     ? "Warmbly can't tell whether the test to \(pending.recipient) went out. Check that inbox before starting over."
                     : "Warmbly didn't hear back about the test to \(pending.recipient). Review the same test again and send it unchanged, so Warmbly asks about that attempt under its original key instead of starting a new test.")
                    .font(.subheadline)
                if !unknown {
                    Button("Review the same test again", systemImage: "arrow.clockwise") { adopt(pending) }
                        .frame(minHeight: 44)
                }
                Button("I checked: start over", systemImage: "square.and.pencil", role: .destructive) { startOverKey = pendingKey }
                    .frame(minHeight: 44)
            } header: {
                Text("Check before trying again")
            }
        } else if let record, let answer = record.answer {
            Section {
                Label("Test accepted", systemImage: "checkmark.circle.fill").foregroundStyle(WTheme.positive)
                LabeledContent("From", value: answer.senderEmail)
                LabeledContent("To", value: answer.recipient)
                if !answer.subject.isEmpty { LabeledContent("Subject", value: answer.subject) }
                LabeledContent("Step", value: "\(answer.review.step.position). \(answer.review.step.title)")
                LabeledContent("Filled in for", value: answer.review.contact?.label ?? "Sample contact")
                Button("Dismiss") { record.clearAnswer() }
            } footer: {
                Text("The server accepted the test and handed it on for sending. This doesn't confirm it arrived; check that inbox. The subject starts with [TEST].")
            }
        }
    }

    /// Puts an uncertain attempt's exact choices back, so its review sends the same bytes under the same key.
    private func adopt(_ pending: CampaignTestReview) {
        accountID = pending.inputs.accountID
        recipient = pending.inputs.recipient
        chosenStep = pending.inputs.stepID
        contactPick["contact_id"] = pending.inputs.contactID.map(WorkspaceValue.string)
        Task { await buildReview() }
    }

    // MARK: Review

    @ViewBuilder private func reviewSheet(_ item: CampaignTestReview) -> some View {
        let kept = CampaignTestSends.peek(campaignID, item.owner)
        let sending = action.busy || kept?.sending == true
        let pending = kept?.pending
        let replay = kept?.replays(item) == true
        let blocked = kept?.unknown == true || (pending != nil && !replay)
        // The record's state as drawn; a tap acts on exactly this, never on a later state.
        let shown = Shown(record: kept.map { ObjectIdentifier($0) }, revision: kept?.revision ?? 0,
                          replayKey: replay ? kept?.pendingKey : nil)
        NavigationStack {
            List {
                Section("From") {
                    Text(item.sender.email)
                    if !item.sender.name.isEmpty { LabeledContent("Name", value: item.sender.name) }
                    if !item.sender.active {
                        Label("This mailbox is \(item.sender.status.workspaceLabel.lowercased()), so the send may be refused.", systemImage: "exclamationmark.triangle")
                            .font(.subheadline).foregroundStyle(WTheme.warning)
                    }
                }
                Section {
                    Text(item.recipient).textSelection(.enabled)
                } header: {
                    Text("To")
                } footer: {
                    if item.fieldsLeaveContact, let contact = item.contact {
                        Text("\(contact.label)'s fields, such as name and company, are written into this email and sent to \(item.recipient), not to \(contact.email.isEmpty ? "the contact" : contact.email).")
                            .foregroundStyle(WTheme.warning)
                    }
                }
                Section("Email") {
                    LabeledContent("Campaign", value: item.campaignName.isEmpty ? "This campaign" : item.campaignName)
                    LabeledContent("Step", value: "\(item.step.position). \(item.step.title)")
                    LabeledContent("Subject", value: "[TEST] " + (item.step.subject.isEmpty ? "(no subject)" : item.step.subject))
                    if item.step.inheritsSubject {
                        Text("This step replies in the thread, so it carries the conversation's subject.")
                            .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                    LabeledContent("Filled in for", value: item.contact.map { $0.email.isEmpty ? $0.label : "\($0.label) · \($0.email)" }
                                   ?? "Sample contact (Test Recipient, Test Company)")
                }
                Section {
                    if let files = item.attachments {
                        if files.isEmpty {
                            Label("No attachments", systemImage: "paperclip")
                        } else {
                            ForEach(files) { file in
                                LabeledContent {
                                    Text(file.size.formatted(.byteCount(style: .file)))
                                } label: {
                                    Label(file.name, systemImage: "paperclip")
                                    Text(file.stepID == nil ? "Every step" : "This step")
                                }
                            }
                        }
                    } else {
                        Label("Warmbly couldn't read which files this step attaches, so the test can't be sent until they're read.",
                              systemImage: "exclamationmark.triangle")
                            .font(.subheadline).foregroundStyle(WTheme.warning)
                        Button {
                            Task { await rereadFiles(item) }
                        } label: {
                            HStack {
                                Label("Read attachments again", systemImage: "arrow.clockwise")
                                if readingFiles { Spacer(); ProgressView() }
                            }
                            .frame(minHeight: 44)
                        }
                        .disabled(readingFiles || sending)
                    }
                    Label(signatureLine(item.sender), systemImage: "signature")
                    Label("The opt-out footer this campaign uses, if any. Its link names no contact, so it suppresses no one.", systemImage: "hand.raised")
                    if item.unsubscribeHeader { Label("A one-click unsubscribe header, as the campaign sends.", systemImage: "envelope.badge") }
                    if item.textOnly { Label("Sent as plain text, like the campaign.", systemImage: "text.alignleft") }
                    Label("Opens and clicks aren't tracked, and the test doesn't count toward the campaign.", systemImage: "eye.slash")
                } header: {
                    Text("Included")
                }
                if sending {
                    Section {
                        HStack { ProgressView(); Text("Sending…") }
                    }
                } else if blocked, let pending {
                    Section {
                        Label("An earlier test to \(pending.recipient) may already have gone out.", systemImage: "questionmark.circle")
                            .foregroundStyle(WTheme.warning)
                        Text("Check that inbox first. A changed test is a new email, so it waits until you start over.")
                            .font(.subheadline)
                        Button("I checked: start over", role: .destructive) { startOverInReviewKey = kept?.pendingKey }
                            .frame(minHeight: 44)
                    }
                } else if replay {
                    Section {
                        Text("This is the same test as the one Warmbly didn't hear back about. Sending it unchanged asks the server about that attempt under its original key instead of starting a new test.")
                            .font(.subheadline)
                    }
                }
            }
            .confirmationDialog("Start a new test?", isPresented: Self.asking($startOverInReviewKey), titleVisibility: .visible,
                                presenting: startOverInReviewKey) { key in
                Button("I checked: start over", role: .destructive) {
                    if CampaignTestSends.peek(campaignID, item.owner)?.reconcile(key) != true { action.error = Self.settledElsewhere }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Only continue if the earlier test did not arrive. A new test sends another real email.")
            }
            .navigationTitle("Review test")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { review = nil }.disabled(sending)
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    send(item, shown)
                } label: {
                    Label(replay ? "Send the same test again" : "Send test to \(item.recipient)", systemImage: "paperplane.fill")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(sending || blocked || readingFiles || item.attachments == nil)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        .interactiveDismissDisabled(sending)
        .workspaceAction(action)
    }

    private func signatureLine(_ sender: CampaignTestSender) -> String {
        switch sender.signature {
        case true?: "The mailbox signature."
        case false?: "No signature: this mailbox has none set to add."
        case nil: "The mailbox signature, if it has one."
        }
    }

    // MARK: Loading

    private func load() async {
        context = nil
        loadError = nil
        guard access.testSend, let owner = env.session.workspaceOwner else { return }
        let identity = env.session.shellIdentity
        let api = env.api
        do {
            async let stepRows: [WorkspaceDocument] = api.get("campaigns/\(campaignID)/steps")
            async let boxes = WorkspaceSource.mailboxes.query.fetchEvery(api, maxPages: 10)
            async let pool: CampaignSendersPage? = try? api.get("campaigns/\(campaignID)/senders")
            let (rows, mailboxes, senders) = try await (stepRows, boxes, pool)
            guard env.session.workspaceOwner == owner, env.session.shellIdentity == identity else { return }
            let steps = CampaignTestStep.emails(rows)
            let list = mailboxes.rows.compactMap(CampaignTestSender.init)
            let pooled = Set((senders?.data ?? []).filter { $0.enabled != false }.map(\.id))
            context = Context(owner: owner, access: identity, steps: steps, senders: list, pooled: pooled,
                              sendersComplete: mailboxes.complete)
            if let stepID {
                chosenStep = steps.contains { $0.id == stepID } ? stepID : ""
            } else if !steps.contains(where: { $0.id == chosenStep }) {
                chosenStep = steps.first?.id ?? ""
            }
            if !list.contains(where: { $0.id == accountID }) {
                let active = list.filter(\.active)
                let inPool = active.filter { pooled.contains($0.id) }
                accountID = inPool.count == 1 ? inPool[0].id : (active.count == 1 ? active[0].id : "")
            }
            if recipient.isEmpty { recipient = env.session.user?.email ?? "" }
        } catch is CancellationError {
        } catch {
            guard env.session.workspaceOwner == owner, env.session.shellIdentity == identity else { return }
            loadError = error.localizedDescription
        }
    }

    /// Reads the chosen step, mailbox and contact fresh and opens the review of exactly those.
    private func buildReview() async {
        guard let context, issue == nil, let owner = env.session.workspaceOwner, owner == context.owner else { return }
        reviewGeneration += 1
        let generation = reviewGeneration
        let asked = inputs
        let accessID = env.session.shellIdentity
        let origin = APIClient.originKey()
        let api = env.api
        reviewing = true
        reviewError = nil
        defer { if generation == reviewGeneration { reviewing = false } }
        do {
            async let campaignValue: WorkspaceValue = api.get("campaigns/\(campaignID)")
            async let stepRows: [WorkspaceDocument] = api.get("campaigns/\(campaignID)/steps")
            async let mailbox: WorkspaceValue = api.get("emails/\(asked.accountID)")
            async let fileList: WorkspaceValue? = try? api.get("campaigns/\(campaignID)/attachments")
            let (campaign, rows, box, attachments) = try await (campaignValue, stepRows, mailbox, fileList)
            var contact: CampaignTestContact?
            if let id = asked.contactID {
                let value: WorkspaceValue = try await api.get("contacts/\(id)")
                guard let found = CampaignTestContact(value.record), found.id == id else {
                    throw CampaignTestError.changed("That contact can't be read anymore.")
                }
                contact = found
            }
            guard generation == reviewGeneration, asked == inputs, env.session.workspaceOwner == owner,
                  !env.session.isSwitchingOrganization, env.session.shellIdentity == accessID,
                  APIClient.originKey() == origin, access.testSend else { return }
            if asked.contactID != nil, !env.session.can(.viewContacts) { return }
            guard WorkspaceRecord.same(campaign.record, campaignID) else {
                throw CampaignTestError.changed("The server answered for another campaign.")
            }
            guard let step = CampaignTestStep.emails(rows).first(where: { $0.id == asked.stepID }) else {
                throw CampaignTestError.changed("That step was deleted or is no longer an email.")
            }
            if asked.stepID == stepID, !step.matches(savedAt: stepSavedAt) {
                throw WorkspaceIssue("This step was saved again since you opened it. Go back and reopen it, so the test is the version you've read.")
            }
            guard let sender = CampaignTestSender(box.record), sender.id == asked.accountID else {
                throw CampaignTestError.changed("That mailbox can't be read anymore.")
            }
            if let listed = context.senders.first(where: { $0.id == sender.id }), listed.email != sender.email {
                throw CampaignTestError.changed("That mailbox now sends from another address. Choose it again.")
            }
            // An unread list stays nil, so the review asks for another read instead of sending unseen files.
            let files = attachments.flatMap { CampaignTestFile.forStep($0, campaignID: campaignID, stepID: step.id) }
            review = CampaignTestReview(
                campaignName: campaign.record.text("name"), step: step, sender: sender, contact: contact,
                textOnly: campaign.record.flag("text_only"), unsubscribeHeader: campaign.record.flag("unsubscribe_header"),
                attachments: files, owner: owner, origin: origin, access: accessID, inputs: asked
            )
        } catch is CancellationError {
        } catch {
            guard generation == reviewGeneration else { return }
            reviewError = Self.readFailure(error)
        }
    }

    /// Reads the step's file list again for an open review whose list couldn't be read; never the files themselves.
    private func rereadFiles(_ item: CampaignTestReview) async {
        guard !readingFiles, item.attachments == nil, review?.id == item.id, item.current(env.session), access.testSend else { return }
        let generation = reviewGeneration
        readingFiles = true
        defer { readingFiles = false }
        let value: WorkspaceValue? = try? await env.api.get("campaigns/\(item.inputs.campaignID)/attachments")
        guard generation == reviewGeneration, review?.id == item.id, item.current(env.session), access.testSend else { return }
        guard let value, let files = CampaignTestFile.forStep(value, campaignID: item.inputs.campaignID, stepID: item.step.id) else {
            action.error = "The attachments still couldn't be read. Nothing was sent. Try again in a moment."
            return
        }
        var updated = item
        updated.attachments = files
        review = updated
    }

    // MARK: Sending

    static let settledElsewhere = "That test was already settled or replaced on another screen, so nothing changed here."

    /// A dialog shown while it names a key, dismissed by clearing it.
    private static func asking(_ key: Binding<String?>) -> Binding<Bool> {
        Binding(get: { key.wrappedValue != nil }, set: { if !$0 { key.wrappedValue = nil } })
    }

    /// The test record as the review sheet drew it when the send button was shown.
    private struct Shown {
        let record: ObjectIdentifier?
        let revision: Int
        /// The uncertain attempt's key when the button offered to replay it.
        let replayKey: String?
    }

    /// Sends exactly what was shown: a replay of the key on screen, or a new test only while the record is unchanged.
    private func send(_ item: CampaignTestReview, _ shown: Shown) {
        guard item.current(env.session), let key = CampaignTestSends.key(campaignID, item.owner) else {
            review = nil
            reviewError = WorkspaceAsk<Void>.outdated
            return
        }
        guard item.attachments != nil else { return }
        let kept = CampaignTestSends.at(key)
        // Another record replaced the one drawn, so nothing it showed applies.
        if let drawn = shown.record, drawn != ObjectIdentifier(kept) {
            action.error = CampaignTestError.stale.localizedDescription
            return
        }
        let choice: CampaignTestSends.Choice = shown.replayKey.map { CampaignTestSends.Choice.replay(key: $0) } ?? .fresh(revision: shown.revision)
        let dispatch = CampaignTestSends.Dispatch(choice)
        action.run({ try await deliver(item, kept, dispatch) }, in: item.owner.orgID)
    }

    /// Checks access and the reviewed content again under the one-send flag, then sends; the review closes only on the server's answer.
    private func deliver(_ item: CampaignTestReview, _ kept: CampaignTestSends, _ dispatch: CampaignTestSends.Dispatch) async throws {
        _ = try await kept.send(env.api, item, dispatch: dispatch) {
            try stillAllowed(item)
            try await recheck(item)
            try stillAllowed(item)
        }
        if review?.id == item.id { review = nil }
    }

    private func stillAllowed(_ item: CampaignTestReview) throws {
        guard item.current(env.session) else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
        guard access.testSend else { throw WorkspaceIssue(denied + " Nothing was sent.") }
        if item.contact != nil, !env.session.can(.viewContacts) {
            throw WorkspaceIssue("Filling in a contact's fields now needs permission to view contacts you no longer have. Nothing was sent.")
        }
    }

    /// The campaign, step, mailbox and contact as the server has them now must be the ones reviewed.
    private func recheck(_ item: CampaignTestReview) async throws {
        let api = env.api
        let inputs = item.inputs
        do {
            async let campaignValue: WorkspaceValue = api.get("campaigns/\(inputs.campaignID)")
            async let stepRows: [WorkspaceDocument] = api.get("campaigns/\(inputs.campaignID)/steps")
            async let mailbox: WorkspaceValue = api.get("emails/\(inputs.accountID)")
            async let fileList: WorkspaceValue = api.get("campaigns/\(inputs.campaignID)/attachments")
            let (campaignRead, rows, box) = try await (campaignValue, stepRows, mailbox)
            let campaign = campaignRead.record
            guard WorkspaceRecord.same(campaign, inputs.campaignID), campaign.text("name") == item.campaignName,
                  campaign.flag("text_only") == item.textOnly, campaign.flag("unsubscribe_header") == item.unsubscribeHeader else {
                throw CampaignTestError.changed("The campaign's name or sending settings changed since you reviewed it.")
            }
            guard let step = CampaignTestStep.emails(rows).first(where: { $0.id == inputs.stepID }) else {
                throw CampaignTestError.changed("The step was deleted or is no longer an email.")
            }
            guard step == item.step else { throw CampaignTestError.changed("The step was saved again or moved since you reviewed it.") }
            guard let sender = CampaignTestSender(box.record), sender.id == inputs.accountID else {
                throw CampaignTestError.changed("That mailbox can't be read anymore.")
            }
            guard sender.email == item.sender.email else { throw CampaignTestError.changed("The mailbox now sends from another address.") }
            guard sender.status == item.sender.status else { throw CampaignTestError.changed("The mailbox's connection status changed.") }
            guard sender.sameSignature(as: item.sender) else { throw CampaignTestError.changed("The mailbox's signature changed.") }
            guard sender == item.sender else { throw CampaignTestError.changed("The mailbox's name changed.") }
            guard let reviewed = item.attachments else {
                throw CampaignTestError.changed("The attachments weren't read for this review.")
            }
            let listed: WorkspaceValue
            do {
                listed = try await fileList
            } catch let failure as APIError {
                if case let .server(status, _) = failure, status == 404 { throw failure }
                throw WorkspaceIssue("The attachments couldn't be checked again, so nothing was sent. Try again.")
            }
            guard let files = CampaignTestFile.forStep(listed, campaignID: inputs.campaignID, stepID: inputs.stepID) else {
                throw WorkspaceIssue("The attachments couldn't be checked again, so nothing was sent. Try again.")
            }
            guard files == reviewed else { throw CampaignTestError.changed("A file was added, replaced or removed since you reviewed it.") }
            if let contact = item.contact {
                guard contact.id == inputs.contactID else { throw CampaignTestError.changed("The contact isn't the one reviewed.") }
                let value: WorkspaceValue = try await api.get("contacts/\(contact.id)")
                guard CampaignTestContact(value.record) == contact else {
                    throw CampaignTestError.changed("The contact was edited since you reviewed it.")
                }
            } else if inputs.contactID != nil {
                throw CampaignTestError.changed("The contact isn't the one reviewed.")
            }
        } catch let failure as APIError {
            if case let .server(status, _) = failure, status == 404 {
                throw CampaignTestError.changed("The campaign, step, mailbox or contact is no longer available.")
            }
            throw failure
        }
    }

    private static func readFailure(_ error: Error) -> String {
        if case let APIError.server(status, _) = error, status == 404 {
            return "The campaign, step, mailbox or contact is no longer available. Choose again."
        }
        return error.localizedDescription
    }
}

/// POST /campaigns-estimate for a saved campaign, read fresh each time; what-if values change only the projection.
struct CampaignEstimateView: View {
    @Environment(AppEnvironment.self) private var env
    let campaign: Campaign
    @State private var loader = CampaignEstimateLoader()
    /// Nil keeps the campaign's own daily limit.
    @State private var dailyLimit: Int?
    @State private var everyDay = false
    @State private var refreshes = 0

    private struct Key: Equatable {
        let limit: Int?
        let everyDay: Bool
        let scope: String
        let unavailable: String?
        let refreshes: Int
    }

    private var unavailable: String? { CampaignEstimateLoader.unavailable(env.session) }
    private var customHours: Bool { campaign.windows.contains { !$0.isEmpty } }

    var body: some View {
        List {
            if let unavailable {
                Section { Label(unavailable, systemImage: "lock").foregroundStyle(WTheme.inkSecondary) }
            } else {
                whatIf
                CampaignEstimateStatusSections(loader: loader) { refreshes += 1 }
                if let p = loader.result {
                    CampaignEstimateSections(projection: p, request: loader.request, updatedAt: loader.updatedAt)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Sending estimate")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Key(limit: dailyLimit, everyDay: everyDay, scope: env.session.shellIdentity,
                      unavailable: unavailable, refreshes: refreshes)) {
            loader.reset()
            guard unavailable == nil else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await load()
        }
        .refreshable { await load() }
    }

    @ViewBuilder private var whatIf: some View {
        Section {
            PreciseIntegerField(
                title: "Daily limit per mailbox",
                state: PreciseIntegerState(dailyLimit ?? campaign.dailyLimit),
                range: CampaignEstimateRequest.dailyLimits, unit: "emails",
                unsetLabel: "Campaign's own", steps: [1, 10, 100],
                note: dailyLimit == nil ? "The campaign's saved limit." : "Only this estimate uses it; the campaign keeps its own.",
                commit: { dailyLimit = $0 }
            )
            if dailyLimit != nil {
                Button("Use the campaign's own limit") { dailyLimit = nil }
            }
            if customHours {
                Text("This campaign has its own hours for each day, so the sending days can't be changed here. If sending every day would finish sooner, it's listed under the scenarios.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            } else {
                Toggle("Send every day of the week", isOn: $everyDay)
            }
        } header: {
            Text("What if")
        } footer: {
            Text("These change the projection only. Nothing is saved.")
        }
    }

    private func load() async {
        let id = campaign.id
        let limit = dailyLimit
        let everyDay = everyDay
        let api = env.api
        await loader.load(session: env.session, api: api) {
            async let fresh: Campaign = api.get("campaigns/\(id)")
            async let stepRows: [CampaignStep] = api.get("campaigns/\(id)/steps")
            async let links: WorkspaceValue = api.get("campaigns/\(id)/segments")
            let (saved, steps, linked) = try await (fresh, stepRows, links)
            let segments = linked.record.rows("data").map { $0.text("segment_id") }.filter { !$0.isEmpty }
            return CampaignEstimateRequest.saved(saved, steps: steps, segmentIDs: segments, dailyLimit: limit, everyDay: everyDay)
        }
    }
}

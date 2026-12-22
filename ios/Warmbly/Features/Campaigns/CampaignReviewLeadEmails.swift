import SwiftUI

extension CampaignReview {
    /// Unwritten AI blocks render as empty spans (tasks.previewAIVariables); this gives them a visible, labelled slot.
    static func previewHTML(_ html: String) -> String {
        guard html.contains("data-ai-pending"),
              let pattern = try? NSRegularExpression(pattern: #"<span data-ai-pending="[^"]*" data-ai-name="([^"]*)"></span>"#) else { return html }
        let range = NSRange(html.startIndex..., in: html)
        // The name is already HTML-escaped by the server.
        let slot = #"<span style="background:#eef2f7;color:#64748b;border-radius:4px;padding:0 4px">[AI: $1, not written yet]</span>"#
        return pattern.stringByReplacingMatches(in: html, range: range, withTemplate: slot)
    }

    static func stepTitle(_ step: WorkspaceDocument) -> String {
        let name = step.text("name").trimmedField
        let position = step.int("position")
        if name.isEmpty { return position > 0 ? "Email \(position)" : "Email" }
        return position > 0 ? "\(position). \(name)" : name
    }
}

/// One lead's review state and emails; `order` is the source list, for previous and next.
struct CampaignLeadReview: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let review: Bool?
    var stepID: String?
    var order: [String]
    @State private var contactID: String
    /// Review mode read here when the caller did not know it.
    @State private var mode: Bool?

    init(campaignID: String, contactID: String, review: Bool? = nil, stepID: String? = nil, order: [String] = []) {
        self.campaignID = campaignID
        self.review = review
        self.stepID = stepID
        self.order = order
        _contactID = State(initialValue: contactID)
    }

    private var access: CampaignReviewAccess { CampaignReviewAccess(session: env.session) }
    private var reviewMode: Bool? { review ?? mode }
    private var index: Int? { order.firstIndex(of: contactID) }

    var body: some View {
        let id = contactID
        let path = "campaigns/\(campaignID)/leads/\(id)"
        WorkspaceScreen("Lead review", .init("\(path)/emails", key: "steps")) { page, _ in
            let lead = page.root.object("lead")
            let status = lead.text("status")
            let email = lead.text("email")
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(CampaignReview.name(lead)).font(.headline)
                    Text([email, lead.text("company")].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
                LabeledContent("Review", value: CampaignReview.status(status))
                if !CampaignReview.meaning(status).isEmpty {
                    Text(CampaignReview.meaning(status)).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
                LabeledContent("From") { Text(Self.from(page.root)).multilineTextAlignment(.trailing) }
                if !lead.strings("missing").isEmpty {
                    Label("No \(CampaignReview.fields(lead.strings("missing"))) on this contact. The emails print it with nothing in its place.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
                if lead.int("personalized") > 0 {
                    Label("\(CampaignReview.plural(lead.int("personalized"), "email")) personalized for this lead", systemImage: "pencil.line")
                        .font(.footnote).foregroundStyle(WTheme.accentDeep)
                }
                if status == "waiting", access.approve {
                    WorkspaceButton("Approve lead", symbol: "checkmark.circle",
                                    confirmation: "Approve \(email)? Their first email goes out on the campaign's schedule.") {
                        let result = try await env.api.change(.post, "campaigns/\(campaignID)/review/approve", ["contact_ids": .strings([id])]).record
                        if result.int("released") == 0 { throw WorkspaceIssue("This lead was no longer waiting for review, so nothing changed.") }
                    }
                } else if status == "ready", reviewMode == true, access.manage {
                    WorkspaceButton("Return to review", symbol: "arrow.uturn.backward",
                                    confirmation: "Hold \(email) for approval again? Nothing is sent to them until someone approves.") {
                        let result = try await env.api.change(.post, "campaigns/\(campaignID)/review/reopen", ["contact_ids": .strings([id])]).record
                        if result.int("held") == 0 { throw WorkspaceIssue("This lead could not be held again: it was emailed or is no longer ready.") }
                    }
                }
            }
            Section("Sending") {
                if status == "waiting" {
                    Label("Waiting for approval. Nothing is sent until it is approved.", systemImage: "hourglass")
                        .foregroundStyle(WTheme.warning)
                    if !lead.object("hold").isEmpty {
                        Text("This lead is also paused, so approving it does not send anything until the pause ends.")
                            .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                } else {
                    CampaignLeadHoldSection(campaignID: campaignID, contactID: id, linksToReview: false)
                        .listRowInsets(EdgeInsets())
                }
                if access.readLeads {
                    NavigationLink("CC contacts") { CampaignLeadCopiesView(campaignID: campaignID, contactID: id) }
                }
            }
            Section {
                let steps = Self.ordered(page.rows, first: stepID)
                WorkspaceRows(steps, empty: "This campaign has no email steps yet.") { step in
                    NavigationLink {
                        ReviewEmailView(campaignID: campaignID, contactID: id, stepID: step.text("step_id"))
                    } label: {
                        WorkspaceRow(CampaignReview.stepTitle(step), Self.summary(step, opened: step.text("step_id") == stepID),
                                     symbol: step.flag("sent") ? "envelope.badge.fill" : "envelope",
                                     color: step.rows("errors").isEmpty && step.strings("errors").isEmpty ? WTheme.accentDeep : WTheme.negative)
                    }
                }
            } header: { Text("Emails") } footer: {
                Text("Each email is shown as it will be sent to this lead.")
            }
        }
        .id(id)
        .toolbar {
            if order.count > 1, let index {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { contactID = order[index - 1] } label: { Image(systemName: "chevron.up") }
                        .disabled(index == 0)
                        .accessibilityLabel("Previous lead")
                    Button { contactID = order[index + 1] } label: { Image(systemName: "chevron.down") }
                        .disabled(index >= order.count - 1)
                        .accessibilityLabel("Next lead")
                        .accessibilityValue("\(index + 1) of \(order.count)")
                }
            }
        }
        .task(id: env.session.currentOrgID) {
            guard review == nil, let fresh: WorkspaceValue = try? await env.api.get("campaigns/\(campaignID)/review") else { return }
            mode = fresh.record.flag("review_leads")
        }
    }

    /// An absent sender is the campaign's choice at send time, never an empty value.
    static func from(_ root: WorkspaceDocument) -> String {
        let from = root.object("from")
        let email = from.text("email")
        guard !email.isEmpty else { return "The mailbox the campaign picks when it sends" }
        let name = from.text("name").trimmedField
        return name.isEmpty ? email : "\(name) <\(email)>"
    }

    private static func ordered(_ steps: [WorkspaceDocument], first: String?) -> [WorkspaceDocument] {
        guard let first, let hit = steps.firstIndex(where: { $0.text("step_id") == first }) else { return steps }
        var out = steps
        out.insert(out.remove(at: hit), at: 0)
        return out
    }

    private static func summary(_ step: WorkspaceDocument, opened: Bool) -> String {
        var parts: [String] = []
        if opened { parts.append("The step you came from") }
        if step.flag("sent") {
            parts.append(CampaignReview.date(step.text("sent_at")).map { "Sent \($0)" } ?? "Sent")
        } else {
            parts.append("Not sent yet")
        }
        if step.flag("personalized") { parts.append("Personalized") } else if !step.text("variant_id").isEmpty { parts.append("A/B variant") }
        if step.flag("threaded") { parts.append("Replies in the thread") }
        let blocks = step.rows("ai_blocks")
        if !blocks.isEmpty {
            parts.append("AI \(blocks.filter { $0.flag("written") }.count) of \(blocks.count) written")
        }
        let errors = step.strings("errors").count
        if errors > 0 { parts.append(CampaignReview.plural(errors, "problem")) }
        if !step.strings("missing").isEmpty { parts.append("No \(CampaignReview.fields(step.strings("missing")))") }
        return parts.joined(separator: " · ")
    }
}

/// One lead's copy of one step, reread after every change so personalization and AI writes show here.
private struct ReviewEmailView: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let contactID: String
    let stepID: String
    @State private var height: CGFloat = 110
    private var leadPath: String { "campaigns/\(campaignID)/leads/\(contactID)" }
    private var path: String { "\(leadPath)/emails/\(stepID)" }
    private var access: CampaignReviewAccess { CampaignReviewAccess(session: env.session) }

    var body: some View {
        WorkspaceScreen("Email", .init("\(leadPath)/emails", key: "steps")) { page, _ in
            let lead = page.root.object("lead")
            if let step = page.rows.first(where: { $0.text("step_id") == stepID }) {
                let sent = step.flag("sent")
                Section {
                    LabeledContent("Email", value: CampaignReview.stepTitle(step))
                    LabeledContent("To", value: lead.text("email"))
                    LabeledContent("From") { Text(CampaignLeadReview.from(page.root)).multilineTextAlignment(.trailing) }
                    LabeledContent("Subject") {
                        Text(step.text("subject").isEmpty ? "No subject" : step.text("subject")).multilineTextAlignment(.trailing)
                    }
                    if step.flag("threaded") {
                        Text("Replies in the lead's thread, so it carries the conversation's subject.")
                            .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                }
                notices(step, lead: lead)
                Section(sent ? "As rendered now" : "As it will be sent") {
                    UniboxWebView(html: CampaignReview.previewHTML(step.text("body_html")), plain: step["body_plain"]?.text,
                                  height: $height, isPreview: true)
                        .frame(height: height)
                }
                aiSection(step, lead: lead)
                if sent {
                    Section {
                        Text("Already sent to this lead, so this email can no longer be edited, reset or approved.")
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                } else if access.edit {
                    Section {
                        NavigationLink {
                            PersonalizedEmailEditor(campaignID: campaignID, contactID: contactID, leadName: CampaignReview.name(lead), step: step)
                        } label: {
                            Label("Edit for this lead", systemImage: "pencil.line")
                        }
                        if step.flag("personalized") {
                            WorkspaceButton("Use the step's copy", symbol: "arrow.counterclockwise", destructive: true,
                                            confirmation: "Drop this lead's own copy of this email? They get the campaign step's copy instead.") {
                                try await env.api.change(.delete, path)
                            }
                        }
                    }
                }
            } else {
                Section { Text("This email step is no longer in the campaign.").foregroundStyle(WTheme.inkSecondary) }
            }
        }
    }

    @ViewBuilder
    private func notices(_ step: WorkspaceDocument, lead: WorkspaceDocument) -> some View {
        let errors = step.strings("errors")
        let missing = step.strings("missing")
        let sentAt = CampaignReview.date(step.text("sent_at"))
        if step.flag("sent") || !errors.isEmpty || !missing.isEmpty || step.flag("personalized") || !step.text("variant_id").isEmpty {
            Section {
                if step.flag("sent") {
                    Label("Sent\(sentAt.map { " \($0)" } ?? ""). This is the current copy rendered for this lead, not a stored copy of the message that went out.",
                          systemImage: "envelope.badge")
                        .foregroundStyle(WTheme.inkSecondary)
                }
                ForEach(errors, id: \.self) { error in
                    Label(error, systemImage: "exclamationmark.octagon").foregroundStyle(WTheme.negative)
                }
                if !missing.isEmpty {
                    Label("This lead has no \(CampaignReview.fields(missing)), and this email prints it with nothing in its place.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                }
                if step.flag("personalized") {
                    let edited = CampaignReview.date(step.text("edited_at"))
                    Label("Personalized for this lead\(edited.map { " on \($0)" } ?? "").", systemImage: "pencil.line")
                        .foregroundStyle(WTheme.accentDeep)
                    if step.flag("step_changed") {
                        Text("The campaign step changed after this copy was saved. This lead still gets their own version.")
                            .font(.footnote).foregroundStyle(WTheme.warning)
                    }
                } else if !step.text("variant_id").isEmpty {
                    Label("This lead gets an A/B variant of this step.", systemImage: "flask")
                        .foregroundStyle(WTheme.inkSecondary)
                }
            }
        }
    }

    @ViewBuilder
    private func aiSection(_ step: WorkspaceDocument, lead: WorkspaceDocument) -> some View {
        let blocks = step.rows("ai_blocks")
        if !blocks.isEmpty {
            let sent = step.flag("sent")
            let pending = blocks.filter { !$0.flag("written") }
            let names = (pending.isEmpty ? blocks : pending).map { $0.text("name", "AI block") }.formatted(.list(type: .and))
            let busy = CampaignAIWriteRuns.shared.busy(campaign: campaignID, contact: contactID, step: stepID)
            let who = CampaignReview.name(lead)
            Section {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    LabeledContent(block.text("name", "AI block"),
                                   value: block.flag("written") ? "Written" : sent ? "Not recorded" : "Not written yet")
                }
                if !sent {
                    if access.writeLead {
                        if !pending.isEmpty {
                            WorkspaceButton("Write the missing AI copy", symbol: "sparkles",
                                            confirmation: "Write the \(names) for \(who) now? " + WorkspaceAICost.confirm(env.session.aiMetered, "it is charged to the workspace's AI balance like writing it at send time, and not again when it sends.")) {
                                try await write(rewrite: false)
                            }
                            .disabled(busy)
                        } else {
                            WorkspaceButton("Write again", symbol: "arrow.clockwise",
                                            confirmation: "Write the \(names) for \(who) again? This replaces what was written" + (env.session.aiMetered == false ? "." : env.session.aiMetered == nil ? " and, if this server charges for AI, is charged again." : " and is charged again.")) {
                                try await write(rewrite: true)
                            }
                            .disabled(busy)
                        }
                        if busy {
                            Text("AI copy is being written for this campaign. Wait for that to finish.")
                                .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        }
                    } else if !pending.isEmpty {
                        Text("AI writes the marked part for this lead when the email sends.")
                            .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                }
            } header: { Text("AI copy") } footer: {
                if !sent { Text("Nothing is written by opening this email. Write it here, or it is written when the email sends.") }
            }
        }
    }

    private func write(rewrite: Bool) async throws {
        let key = CampaignAIWriteRuns.key(campaignID, contactID, stepID)
        guard CampaignAIWriteRuns.shared.claim(lead: key, campaign: campaignID) else {
            throw WorkspaceIssue("AI copy is already being written for this lead or campaign. Wait for it to finish.")
        }
        defer { CampaignAIWriteRuns.shared.release(lead: key) }
        do {
            try await env.api.change(.post, "\(path)/write", rewrite ? ["rewrite": .bool(true)] : [:])
        } catch let failure as APIError {
            if let message = CampaignReview.aiRefusal(failure.code) { throw WorkspaceIssue(message) }
            throw failure
        }
    }
}

/// The lead's own copy of a step; a failed save keeps the draft, and a save refuses if the email changed since opening.
private struct PersonalizedEmailEditor: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let contactID: String
    let leadName: String
    let opened: WorkspaceDocument
    let original: WorkspaceDocument
    @State private var data: WorkspaceDocument

    private static let keys = ["subject", "body_html", "body_plain"]

    init(campaignID: String, contactID: String, leadName: String, step: WorkspaceDocument) {
        self.campaignID = campaignID
        self.contactID = contactID
        self.leadName = leadName
        opened = step
        original = step.object("source").only(Self.keys)
        _data = State(initialValue: step.object("source").only(Self.keys))
    }

    private var stepID: String { opened.text("step_id") }
    private var threaded: Bool { opened.flag("threaded") }

    /// leadreview.Personalize's checks, so the save is refused here with the same words.
    private var issue: String? {
        if data.text("body_html").trimmedField.isEmpty && data.text("body_plain").trimmedField.isEmpty { return "The email needs a body." }
        if data.text("subject").unicodeScalars.count > 998 { return "The subject is longer than 998 characters." }
        if data.text("body_html").utf8.count > 524_288 || data.text("body_plain").utf8.count > 262_144 { return "The email is too long." }
        return nil
    }

    var body: some View {
        WorkspaceEditor("Personalize", valid: data.only(Self.keys) != original && issue == nil, save: save) {
            Section {
                Text("Editing \(CampaignReview.stepTitle(opened)) for \(leadName) only. Merge fields and AI blocks still fill in when it sends.")
                    .font(.footnote)
                if threaded {
                    Text("This email replies in the lead's thread, so it goes out with the conversation's subject: \(opened.text("subject")).")
                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
                if let issue, data.only(Self.keys) != original {
                    Text(issue).font(.footnote).foregroundStyle(WTheme.negative)
                }
            }
            CampaignCopyFields(data: $data, campaignID: campaignID, stepID: stepID, supportsCode: false, subjectNeeded: !threaded)
        }
    }

    private func save() async throws {
        let leadPath = "campaigns/\(campaignID)/leads/\(contactID)"
        let fresh: WorkspaceValue = try await env.api.get("\(leadPath)/emails")
        guard let now = fresh.record.rows("steps").first(where: { $0.text("step_id") == stepID }) else {
            throw WorkspaceIssue("This email step is no longer in the campaign, so nothing was saved.")
        }
        if now.flag("sent") {
            throw WorkspaceIssue("This lead already received this email, so its copy can no longer change.")
        }
        let changed = now.object("source").only(Self.keys) != original
            || now.flag("personalized") != opened.flag("personalized")
            || now.text("edited_at") != opened.text("edited_at")
            || now.flag("step_changed") != opened.flag("step_changed")
        if changed {
            throw WorkspaceIssue("This email changed since you opened it, so nothing was saved. Your edit is still here: copy what you need, then go back and open it again.")
        }
        try await env.api.change(.put, "\(leadPath)/emails/\(stepID)", data.only(Self.keys))
    }
}

import SwiftUI

/// Workspace sending rules or a campaign's overrides; writes need manage settings, overrides read with view campaigns.
struct OutreachSettingsView: View {
    @Environment(AppEnvironment.self) private var env
    var path = "outreach/settings"
    var campaign = false

    private var canRead: Bool { !env.session.restricted && (campaign ? env.session.can(.viewCampaigns) : env.session.can(.manageSettings)) }
    private var canEdit: Bool { !env.session.restricted && env.session.canAct(.manageSettings) }

    /// Why a member who can read these can't change them, or nil when they can.
    private var lockedReason: String? {
        if canEdit { return nil }
        if !env.session.workspaceWritable { return "This workspace is paused by its reseller, so its rules can be read but not changed." }
        return "Your role can read these rules but not change them. Changing them needs manage settings."
    }

    var body: some View {
        if canRead {
            WorkspaceScreen(campaign ? "Campaign rules" : "Sending rules", .init(path)) { page, _ in
                let settings = campaign ? page.root.object("overrides") : page.root
                if canEdit {
                    Section {
                        NavigationLink {
                            OutreachEditor(path: path, campaign: campaign, original: settings, data: settings, owner: env.session.workspaceOwner)
                        } label: {
                            Label(campaign ? "Edit this campaign's rules" : "Edit sending rules", systemImage: "slider.horizontal.3")
                                .frame(minHeight: 44, alignment: .leading)
                        }
                        if !campaign {
                            WorkspaceButton("Restore defaults", symbol: "arrow.counterclockwise", destructive: true,
                                            confirmation: Self.restoreMessage(settings)) {
                                try await restore(shown: settings)
                            }
                        }
                    } footer: {
                        Text(campaign
                             ? "These rules apply to this campaign in place of the workspace's. Inbox tagging questions and languages always come from the workspace."
                             : "Every campaign follows these unless it carries its own rules.")
                    }
                } else if let lockedReason {
                    Section { Label(lockedReason, systemImage: "lock").foregroundStyle(.secondary) }
                }
                ForEach(OutreachRules.sections) { section in
                    Section {
                        ForEach(Array(OutreachRules.summary(section.id, settings.object(section.id), campaign: campaign).enumerated()), id: \.offset) { _, line in
                            LabeledContent(line.0) { Text(line.1).multilineTextAlignment(.trailing) }
                        }
                    } header: {
                        Label(section.title, systemImage: section.symbol)
                    }
                }
                if !campaign {
                    OutreachQuestionSummary(questions: settings.object("inbox_tagging").rows("questions"))
                }
            }
        } else {
            ContentUnavailableView("Sending rules", systemImage: "lock",
                                   description: Text("Your role can't view these settings. Ask a workspace admin for manage settings."))
        }
    }

    /// Restores the server's defaults, only if what the member reviewed is still what is saved.
    private func restore(shown: WorkspaceDocument) async throws {
        guard !env.session.restricted, env.session.canAct(.manageSettings) else {
            throw WorkspaceIssue("Your access changed, so nothing was restored.")
        }
        let latest: WorkspaceDocument = try await env.api.get(path)
        guard latest == shown else {
            throw WorkspaceIssue("Someone changed these rules after you opened them, so nothing was restored. Pull to refresh, check them, then restore again if you still want to.")
        }
        try await env.api.change(.patch, path, ["settings": .object([:])])
    }

    /// What restoring removes, read from the rules on screen.
    static func restoreMessage(_ settings: WorkspaceDocument) -> String {
        let tagging = settings.object("inbox_tagging")
        var lost: [String] = []
        let questions = tagging.rows("questions").count
        if questions > 0 { lost.append("deletes \(questions) tagging \(questions == 1 ? "question" : "questions"), so their labels stop being filed") }
        let languages = tagging.strings("languages").count
        if languages > 0 { lost.append("clears \(languages) tagging \(languages == 1 ? "language" : "languages")") }
        let tags = settings.object("external_warmup").strings("tags").count
        if tags > 0 { lost.append("clears \(tags) warmup \(tags == 1 ? "tag" : "tags"), so that mail shows in the inbox again") }
        if settings.object("unsubscribe").text("mode", "text") != "text" || !settings.object("unsubscribe").text("text").isEmpty {
            lost.append("puts back the default reply-to-opt-out sentence")
        }
        if settings.object("send_time_optimization").flag("enabled") { lost.append("turns local sending hours off") }
        let detail = lost.isEmpty ? "" : " This " + lost.joined(separator: ", ") + "."
        return "Every sending rule in this workspace returns to Warmbly's default.\(detail) Campaigns with their own rules keep them. This can't be undone."
    }

    /// What a campaign can carry: tagging questions and languages belong to the workspace.
    static func campaignScoped(_ settings: WorkspaceDocument) -> WorkspaceDocument {
        var scoped = settings
        var tagging = scoped.object("inbox_tagging")
        tagging["questions"] = nil
        tagging["languages"] = nil
        if scoped["inbox_tagging"] != nil { scoped["inbox_tagging"] = .object(tagging) }
        return scoped
    }
}

/// The workspace's tagging questions, read-only.
private struct OutreachQuestionSummary: View {
    let questions: [WorkspaceDocument]

    var body: some View {
        Section {
            if questions.isEmpty {
                Text("None yet. A question files a label of its own on replies that match it.").foregroundStyle(.secondary)
            }
            ForEach(WorkspaceKeyedRow.key(questions)) { item in
                OutreachQuestionRow(question: item.row)
            }
        } header: {
            Label("Tagging questions", systemImage: "questionmark.bubble")
        }
    }
}

/// One question's text, labels and what a match does.
struct OutreachQuestionRow: View {
    let question: WorkspaceDocument

    private var outcome: String {
        let choice = question.text("type") == "choice"
        let labels = OutreachRules.labels(of: question).joined(separator: ", ")
        let action = question.object("action")
        let what: String
        if choice {
            what = "Choice: " + labels
        } else {
            let act = OutreachRules.actions.first { $0.id == action.text("type") }?.label ?? "Label only"
            what = "Yes files \(labels.isEmpty ? "no label" : labels) · \(act)" + (action.text("type") == "hold" ? " \(action.int("hold_days", OutreachRules.questionHoldDefault)) days" : "")
        }
        return what + (question.flag("automated") ? " · also asks automated mail" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(question.text("question", "Untitled question")).foregroundStyle(WTheme.ink)
            Text(outcome).font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct OutreachEditor: View {
    @Environment(AppEnvironment.self) private var env
    let path: String
    let campaign: Bool
    /// What the edits are measured against: the rules as opened, or as last reconciled with newer saved ones.
    @State var original: WorkspaceDocument
    @State var data: WorkspaceDocument
    /// The member and workspace these rules were opened in; a save anywhere else is refused.
    let owner: WorkspaceOwner?
    @State private var conflict: Conflict?

    private struct Conflict {
        let latest: WorkspaceDocument
        let fields: [String]
    }

    private var savedQuestions: [WorkspaceDocument] { original.object("inbox_tagging").rows("questions") }
    private var issues: [OutreachRules.Issue] { OutreachRules.issues(data, campaign: campaign, saved: savedQuestions) }
    private var changes: [OutreachRules.Change] { OutreachRules.changes(from: original, to: data) }

    /// The review shown before saving; a change after it was shown voids the answer.
    private var review: String {
        let lines = changes.map { change in "• " + change.line + (change.warning.map { " (\($0))" } ?? "") }
        let scope = campaign ? "this campaign" : "every campaign in this workspace that has no rules of its own"
        return "Save \(changes.count) \(changes.count == 1 ? "change" : "changes")? They apply to \(scope).\n\n" + lines.joined(separator: "\n")
    }

    var body: some View {
        WorkspaceEditor(campaign ? "Campaign rules" : "Sending rules", valid: issues.isEmpty && !changes.isEmpty && conflict == nil,
                        confirmation: review, save: { try await save() }) {
            if let conflict {
                Section {
                    Text("Someone saved newer values for \(conflict.fields.joined(separator: ", ")) while you were editing. Nothing was saved.")
                    Button("Keep my values for these") { resolve(conflict, preferMine: true) }
                        .frame(minHeight: 44)
                    Button("Use the newer saved values") { resolve(conflict, preferMine: false) }
                        .frame(minHeight: 44)
                } header: {
                    Label("Newer settings were saved", systemImage: "exclamationmark.triangle")
                } footer: {
                    Text("Either way, everything else you changed is kept and the rest of the newer settings stay as saved.")
                }
            }
            if !issues.isEmpty {
                Section("Fix before saving") {
                    ForEach(issues) { issue in
                        Label(issue.message, systemImage: "exclamationmark.circle").foregroundStyle(WTheme.negative)
                    }
                }
            }
            Section("Your changes") {
                if changes.isEmpty {
                    Text("Nothing changed yet. Open a section below to edit it.").foregroundStyle(.secondary)
                }
                ForEach(changes) { change in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(change.line)
                        if let warning = change.warning {
                            Label(warning, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Section {
                ForEach(OutreachRules.sections) { section in
                    let count = issues.filter { $0.section == section.id }.count
                    NavigationLink {
                        OutreachSectionForm(section: section, data: $data, campaign: campaign, saved: savedQuestions)
                    } label: {
                        HStack {
                            Label(section.title, systemImage: section.symbol)
                            Spacer()
                            if count > 0 {
                                Text("\(count) to fix").font(.footnote).foregroundStyle(WTheme.negative)
                            }
                        }
                        .frame(minHeight: 44)
                    }
                    .accessibilityHint(count > 0 ? "\(count) problems to fix" : "")
                }
            } header: {
                Text("Sections")
            } footer: {
                if campaign { Text("Inbox tagging questions and languages come from the workspace and are edited there.") }
            }
        }
    }

    /// Saves only what the member changed, onto the newest saved rules, for the workspace and record they were opened for.
    private func save() async throws {
        guard let owner, env.session.workspaceOwner == owner else {
            throw WorkspaceIssue("The workspace or account changed since these rules were opened, so nothing was saved. Your edits are still here.")
        }
        guard !env.session.restricted, env.session.canAct(.manageSettings) else {
            throw WorkspaceIssue("Your access changed, so nothing was saved. Your edits are still here.")
        }
        let root: WorkspaceDocument = try await env.api.get(path)
        let latest = campaign ? root.object("overrides") : root
        let (merged, conflicts) = OutreachRules.rebase(original: original, draft: data, latest: latest)
        if !conflicts.isEmpty {
            conflict = Conflict(latest: latest, fields: conflicts)
            throw WorkspaceIssue("Someone saved newer values for \(conflicts.joined(separator: ", ")) while you were editing, so nothing was saved. Choose which to keep at the top of the form.")
        }
        let problems = OutreachRules.issues(merged, campaign: campaign, saved: latest.object("inbox_tagging").rows("questions"))
        if !problems.isEmpty {
            throw WorkspaceIssue("Combined with newer saved settings, this needs fixing first: " + problems.map(\.message).joined(separator: " "))
        }
        try await env.api.change(.patch, path, ["settings": .object(campaign ? OutreachSettingsView.campaignScoped(merged) : merged)])
    }

    /// Measures the edits against the newer saved rules, keeping every other change the member made.
    private func resolve(_ conflict: Conflict, preferMine: Bool) {
        let (merged, _) = OutreachRules.rebase(original: original, draft: data, latest: conflict.latest, preferMine: preferMine)
        original = conflict.latest
        data = merged
        self.conflict = nil
    }
}

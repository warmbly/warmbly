import SwiftUI

/// Floating bottom-center selection bar shown when contacts are multi-selected,
/// matching the dashboard's SelectionBar convention: an ink pill with a mono
/// count plus bulk actions (edit membership/subscription, delete).
struct ContactSelectionBar: View {
    let count: Int
    let onEdit: () -> Void
    let onDelete: () -> Void
    /// Extra bulk actions (verification, enrichment) behind a More menu; empty hides it.
    var actions: [ContactBulkMenuAction] = []
    /// Read-only members keep the bar for actions they may take; false hides Edit and Delete.
    var canWrite = true

    var body: some View {
        HStack(spacing: 4) {
            ViewThatFits(in: .horizontal) {
                countLabel(showsWord: true)
                countLabel(showsWord: false)
            }
            .layoutPriority(1)
            .padding(.leading, 8)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(count) selected")

            Spacer(minLength: 4)

            if canWrite {
                Button(action: onEdit) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            Image(systemName: "slider.horizontal.3").font(.system(size: 12, weight: .medium))
                            Text("Edit").font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        Image(systemName: "slider.horizontal.3").font(.system(size: 13, weight: .medium))
                            .padding(.horizontal, 12)
                    }
                    .foregroundStyle(WTheme.ink)
                    .frame(minHeight: 34)
                    .background(WTheme.inkInverse, in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TapScaleStyle())
                .disabled(count == 0)
                .opacity(count == 0 ? 0.5 : 1)
                .accessibilityLabel("Edit selected")
            }

            if !actions.isEmpty {
                Menu {
                    ForEach(actions) { item in
                        Button(item.title, systemImage: item.symbol, role: item.destructive ? .destructive : nil, action: item.perform)
                    }
                } label: {
                    circle("ellipsis", tint: WTheme.inkInverse)
                }
                .disabled(count == 0)
                .opacity(count == 0 ? 0.5 : 1)
                .accessibilityLabel("More actions")
            }

            if canWrite {
                Button(role: .destructive, action: onDelete) {
                    circle("trash", tint: WTheme.negative)
                }
                .buttonStyle(TapScaleStyle())
                .disabled(count == 0)
                .opacity(count == 0 ? 0.5 : 1)
                .accessibilityLabel("Delete selected")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 2)
        .padding(.vertical, 1)
        .background(WTheme.ink, in: Capsule())
        .padding(.horizontal, 16)
    }

    private func countLabel(showsWord: Bool) -> some View {
        HStack(spacing: 6) {
            Text("\(count)")
                .font(WFont.meta(15, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(WTheme.inkInverse)
                .contentTransition(.numericText())
            if showsWord {
                Text("selected")
                    .font(WFont.meta(10.5, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(WTheme.inkInverse.opacity(0.6))
            }
        }
        .fixedSize()
    }

    /// A 34pt circle drawn inside a 44pt hit area.
    private func circle(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 34, height: 34)
            .background(WTheme.inkInverse.opacity(0.1), in: Circle())
            .overlay(Circle().strokeBorder(WTheme.inkInverse.opacity(0.14), lineWidth: 1))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

/// One entry in the selection bar's More menu.
struct ContactBulkMenuAction: Identifiable {
    let title: String
    let symbol: String
    var destructive = false
    let perform: () -> Void
    var id: String { title }

    init(title: String, symbol: String, destructive: Bool = false, perform: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.destructive = destructive
        self.perform = perform
    }
}

// MARK: - Bulk edit sheet

/// Membership, subscription and custom-field changes for many contacts in one reviewed PATCH /contacts, bound to the context the sheet opened with.
struct ContactBulkEditSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let ids: [String]
    let categories: [ContactCategory]
    /// Campaigns the caller already loaded; the sheet pages the full list itself.
    let campaigns: [ContactMiniCampaign]
    /// Kept for existing callers; the sheet loads campaigns itself and reports a failure.
    let loadCampaigns: () async -> Void
    /// A select-all over the filtered list; when set it replaces `ids`.
    var selection: ContactSelection?
    /// How many contacts the selection covers, for the title and confirmation.
    var count: Int?
    /// The campaign or segment the selection was made in.
    var scope: ContactBulkScope?
    var onApplied: (@MainActor () async -> Void)?

    init(ids: [String], categories: [ContactCategory], campaigns: [ContactMiniCampaign],
         loadCampaigns: @escaping () async -> Void,
         selection: ContactSelection? = nil, count: Int? = nil,
         scope: ContactBulkScope? = nil, onApplied: (@MainActor () async -> Void)? = nil) {
        self.ids = ids
        self.categories = categories
        self.campaigns = campaigns
        self.loadCampaigns = loadCampaigns
        self.selection = selection
        self.count = count
        self.scope = scope
        self.onApplied = onApplied
    }

    /// The draft frozen when the member opened the review; Apply sends exactly this.
    private struct Plan {
        let draft: ContactBulkDraft
        let body: ContactBulkEditBody
    }

    @State private var draft = ContactBulkDraft()
    @State private var fieldNames = ContactFieldNames()
    @State private var campaignChoices = ContactCampaignChoices()
    /// Who, where and with which access the sheet opened; a change voids the draft.
    @State private var opened: WorkspaceAsk<Void>?
    @State private var scopeLost = false
    @State private var plan: Plan?
    @State private var showReview = false
    @State private var confirmDiscard = false
    @State private var confirmApply = false
    @State private var action = WorkspaceAction()
    /// The last apply; while its outcome is uncertain only the same reviewed request may reuse its key.
    @State private var pending: ContactBulkIntent?
    @State private var failure: ContactKeyedFailure?
    @State private var finished = false
    @State private var confirmNew = false
    /// The API sign-in the sheet opened under.
    @State private var identity: Int?
    /// Whether the attempt in flight resends an uncertain one.
    @State private var retrying = false

    private var uncertain: Bool { pending != nil && failure?.uncertain == true }

    private var access: ContactBulkAccess { ContactBulkAccess(session: env.session) }
    private var allMatching: Bool { selection?.all == true }
    private var total: Int { count ?? (allMatching ? 0 : ids.count) }
    private var phrase: String { "\(allMatching ? "about " : "")\(total.formatted()) contact\(total == 1 ? "" : "s")" }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Edit \(phrase)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { requestClose() }
                    }
                    if access.write, !scopeLost {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Review") { review() }
                                .fontWeight(.semibold)
                                .disabled(!draft.problems.isEmpty || action.busy)
                        }
                    }
                }
                .navigationDestination(isPresented: $showReview) { reviewPage }
        }
        .interactiveDismissDisabled(draft.touched || action.busy)
        .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        } message: {
            Text("Nothing has been applied to these contacts yet.")
        }
        .workspaceAction(action)
        .presentationDragIndicator(.visible)
        .task {
            if opened == nil { opened = WorkspaceAsk((), message: "", session: env.session) }
            guard access.write else { return }
            await loadCampaignChoices()
        }
        .task { if access.write { await fieldNames.load(env.session) } }
        .task { if identity == nil { identity = await env.api.identity } }
        .onChange(of: env.session.currentOrgID) { checkScope() }
        .onChange(of: env.session.user?.id) { checkScope() }
        .onChange(of: env.session.shellIdentity) { checkScope() }
        // Editing after an uncertain apply keeps the warning; only a separately confirmed new change replaces it.
        .onChange(of: draft) { if !uncertain { failure = nil } }
    }

    // MARK: Form

    @ViewBuilder
    private var content: some View {
        if scopeLost {
            ContentUnavailableView {
                Label("Workspace or access changed", systemImage: "arrow.triangle.2.circlepath")
            } description: {
                Text(uncertain
                     ? "Your workspace, account or role changed while this was open, so the selection and changes were cleared. An earlier apply may already have changed these contacts; check them before applying again."
                     : "Your workspace, account or role changed while this was open, so the selection and changes were cleared. Nothing was applied. Select the contacts again to continue.")
            } actions: {
                Button("Close") { dismiss() }.buttonStyle(.borderedProminent)
            }
        } else if !access.write {
            ContentUnavailableView("Needs Manage contacts", systemImage: "lock",
                                   description: Text("Editing contacts in bulk needs a role that can manage contacts across the whole workspace."))
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            appliesToSection
            if uncertain {
                Section {
                    Label("An earlier apply didn't confirm and may already have changed these contacts. Check them before applying again.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                }
            }
            campaignSection
            labelSection
            subscriptionSection
            fieldSection
            summarySection
        }
        .contactFormChrome()
    }

    private var appliesToSection: some View {
        Section {
            LabeledContent("Contacts", value: phrase)
            Text(selectionExplanation).font(.footnote).foregroundStyle(.secondary)
            if let scope { Text(scope.phrase).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("Applies to")
        }
    }

    private var selectionExplanation: String {
        guard allMatching else { return "Exactly the contacts you ticked. The list is fixed now, so later changes to the search don't affect it." }
        let excluded = selection?.exclude?.count ?? 0
        let minus = excluded > 0 ? ", minus the \(excluded.formatted()) you unticked" : ""
        return "Every contact matching your search when you apply\(minus). The number is an estimate and can change if contacts are added or edited before then."
    }

    @ViewBuilder
    private var campaignSection: some View {
        if access.campaigns {
            Section {
                if campaignChoices.loading && !campaignChoices.loaded && campaignChoices.items.isEmpty {
                    HStack { ProgressView(); Text("Loading campaigns…").foregroundStyle(.secondary) }
                }
                if let issue = campaignChoices.issue {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(issue).font(.footnote).foregroundStyle(WTheme.warning)
                        Button("Try again") { Task { await loadCampaignChoices() } }
                            .frame(minHeight: 44)
                            .disabled(campaignChoices.loading)
                    }
                }
                if !campaignOptions.isEmpty || !draft.addCampaigns.isEmpty || !draft.removeCampaigns.isEmpty {
                    NavigationLink {
                        ContactBulkChoiceList(title: "Add to campaigns", options: campaignOptions,
                                              selection: $draft.addCampaigns, counterpart: $draft.removeCampaigns,
                                              counterpartNote: "Being removed",
                                              footer: "Selected contacts become leads of these campaigns. People already in one are left as they are.")
                    } label: {
                        pickedRow("Add to", symbol: "plus.circle", names: names(draft.addCampaigns, campaign: true))
                    }
                    if !draft.addCampaigns.isEmpty {
                        Toggle(isOn: $draft.skipActive) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Skip people another campaign is emailing")
                                Text("Leaves out anyone waiting for, receiving or paused in another live campaign's sequence.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(minHeight: 44)
                    }
                    NavigationLink {
                        ContactBulkChoiceList(title: "Remove from campaigns", options: campaignOptions,
                                              selection: $draft.removeCampaigns, counterpart: $draft.addCampaigns,
                                              counterpartNote: "Being added",
                                              footer: "Their sequence in these campaigns stops and a linked segment won't add them back. The contacts stay in your workspace.")
                    } label: {
                        pickedRow("Remove from", symbol: "minus.circle", names: names(draft.removeCampaigns, campaign: true))
                    }
                } else if campaignChoices.loaded {
                    Text("No campaigns yet.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Campaigns")
            } footer: {
                Text("A running campaign emails new leads on its schedule. Unsubscribed and suppressed contacts are never emailed.")
            }
            .onChange(of: draft.addCampaigns) { _, added in if added.isEmpty { draft.skipActive = false } }
        } else {
            Section("Campaigns") {
                Text("Your role can't see campaigns, so campaign changes aren't available here.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var labelSection: some View {
        Section {
            if categories.isEmpty {
                Text("No labels yet. Create them from Contacts.").foregroundStyle(.secondary)
            } else {
                NavigationLink {
                    ContactBulkChoiceList(title: "Add labels", options: labelOptions,
                                          selection: $draft.addLabels, counterpart: $draft.removeLabels,
                                          counterpartNote: "Being removed")
                } label: {
                    pickedRow("Add", symbol: "plus.circle", names: names(draft.addLabels, campaign: false))
                }
                NavigationLink {
                    ContactBulkChoiceList(title: "Remove labels", options: labelOptions,
                                          selection: $draft.removeLabels, counterpart: $draft.addLabels,
                                          counterpartNote: "Being added",
                                          footer: "The label comes off these contacts. The label itself isn't deleted.")
                } label: {
                    pickedRow("Remove", symbol: "minus.circle", names: names(draft.removeLabels, campaign: false))
                }
            }
        } header: {
            Text("Labels")
        }
    }

    private var subscriptionSection: some View {
        Section {
            Picker("Subscription", selection: $draft.subscription) {
                Text("Leave as is").tag(ContactBulkDraft.Subscription.leave)
                Text("Subscribe").tag(ContactBulkDraft.Subscription.subscribe)
                Text("Unsubscribe").tag(ContactBulkDraft.Subscription.unsubscribe)
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Subscription")
        } footer: {
            switch draft.subscription {
            case .leave: Text("Marketing consent. Leave it alone unless you mean to change it.")
            case .subscribe: Text("Only subscribe people who agreed to hear from you. Campaigns may email them again; suppressed addresses stay suppressed.")
            case .unsubscribe: Text("Campaigns stop emailing them. The contacts and their history stay.")
            }
        }
    }

    private var fieldSection: some View {
        Section {
            ForEach($draft.fields) { $change in
                fieldRow($change)
            }
            Button {
                withAnimation(.snappy) { draft.fields.append(ContactFieldChange()) }
            } label: {
                Label("Add a field change", systemImage: "plus").frame(minHeight: 44, alignment: .leading)
            }
            .disabled(draft.fields.count >= ContactBulkDraft.maxFieldChanges)
        } header: {
            Text("Custom fields")
        } footer: {
            Text(draft.fields.count >= ContactBulkDraft.maxFieldChanges
                 ? "That's the most field changes one apply can carry."
                 : "Changes run top to bottom on every selected contact. Field names match exactly, including capitals.")
        }
    }

    private func fieldRow(_ change: Binding<ContactFieldChange>) -> some View {
        let value = change.wrappedValue
        let index = draft.fields.firstIndex { $0.id == value.id } ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Change \(index + 1)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button("Move up", systemImage: "arrow.up") { move(value.id, by: -1) }.disabled(index == 0)
                    Button("Move down", systemImage: "arrow.down") { move(value.id, by: 1) }.disabled(index >= draft.fields.count - 1)
                    Button("Remove this change", systemImage: "trash", role: .destructive) {
                        withAnimation(.snappy) { draft.fields.removeAll { $0.id == value.id } }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 18)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Options for change \(index + 1)")
            }
            Picker("Action", selection: change.kind) {
                ForEach(ContactFieldChange.Kind.allCases) { kind in
                    Label(kind.title, systemImage: kind.symbol).tag(kind)
                }
            }
            .pickerStyle(.menu)
            .frame(minHeight: 44)
            NavigationLink {
                ContactFieldNamePicker(title: value.kind == .rename ? "Field to rename" : "Field", name: change.name,
                                       fieldNames: fieldNames, allowCreate: value.kind == .set)
            } label: {
                LabeledContent("Field", value: value.key.isEmpty ? "Choose" : value.key)
                    .frame(minHeight: 44)
            }
            switch value.kind {
            case .set:
                TextField("Value", text: change.value, axis: .vertical)
                    .lineLimit(1...4)
                    .frame(minHeight: 44)
            case .rename:
                NavigationLink {
                    ContactFieldNamePicker(title: "New name", name: change.value, fieldNames: fieldNames, allowCreate: true)
                } label: {
                    LabeledContent("New name", value: value.newName.isEmpty ? "Choose" : value.newName)
                        .frame(minHeight: 44)
                }
            case .remove:
                EmptyView()
            }
            Text(value.kind.hint).font(.caption).foregroundStyle(.secondary)
            if value.touched || draft.fields.count > 1, let problem = value.problem {
                Label(problem, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(WTheme.warning)
            }
        }
        .padding(.vertical, 4)
    }

    private var summarySection: some View {
        Section {
            let lines = summaryLines(draft)
            if lines.isEmpty {
                Text("Nothing yet. Pick a change above.").foregroundStyle(.secondary)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Label(line.text, systemImage: line.symbol)
                    .foregroundStyle(line.destructive ? WTheme.negative : WTheme.ink)
            }
            let problems = draft.hasChanges ? draft.problems : []
            ForEach(problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(WTheme.warning)
            }
            ForEach(draft.warnings(known: fieldNames.names), id: \.self) { warning in
                Label(warning, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
            }
            if draft.touched {
                Button("Clear all changes", role: .destructive) { withAnimation(.snappy) { draft = ContactBulkDraft() } }
                    .frame(minHeight: 44)
            }
        } header: {
            Text("Will apply")
        } footer: {
            if !draft.problems.isEmpty, draft.hasChanges { Text("Fix or remove the incomplete changes to review.") }
        }
    }

    private func pickedRow(_ title: String, symbol: String, names: [String]) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(WTheme.inkSecondary).frame(width: 20)
            Text(title).foregroundStyle(WTheme.ink)
            Spacer(minLength: 8)
            Text(names.isEmpty ? "None" : names.joined(separator: ", "))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(minHeight: 44)
    }

    // MARK: Review

    private var reviewPage: some View {
        List {
            if let plan {
                Section("Applies to") {
                    LabeledContent("Contacts", value: phrase)
                    Text(selectionExplanation).font(.footnote).foregroundStyle(.secondary)
                    if let scope { Text(scope.phrase).font(.footnote).foregroundStyle(.secondary) }
                }
                Section("Changes, in order") {
                    ForEach(Array(summaryLines(plan.draft).enumerated()), id: \.offset) { _, line in
                        Label(line.text, systemImage: line.symbol)
                            .foregroundStyle(line.destructive ? WTheme.negative : WTheme.ink)
                    }
                }
                let notes = effectNotes(plan.draft)
                if !notes.isEmpty {
                    Section("Good to know") {
                        ForEach(notes, id: \.self) { Text($0).font(.footnote) }
                    }
                }
                let warnings = plan.draft.warnings(known: fieldNames.names)
                if !warnings.isEmpty {
                    Section("Check") {
                        ForEach(warnings, id: \.self) { Label($0, systemImage: "info.circle").font(.footnote) }
                    }
                }
                if let failure {
                    Section {
                        Label(failure.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                        if uncertain {
                            Button("Start a new change…", systemImage: "plus.circle") { confirmNew = true }
                                .frame(minHeight: 44)
                                .disabled(action.busy)
                        }
                    } footer: {
                        if uncertain, failure.resendable, pending?.fresh == true, pending?.matches(plan.body) == true {
                            Text("Applying again sends the same request with its key, so Warmbly answers with the first attempt's result if it arrived.")
                        } else if uncertain {
                            Text("Check a few of these contacts first. A new change is reviewed and confirmed again.")
                        }
                    }
                }
                Section {
                    Button(role: plan.draft.destructive ? .destructive : nil) {
                        if needsConfirmation(plan.draft) { confirmApply = true } else { apply(plan) }
                    } label: {
                        HStack {
                            Spacer()
                            if action.busy { ProgressView() } else { Text(applyTitle(plan.draft)).fontWeight(.semibold) }
                            Spacer()
                        }
                        .frame(minHeight: 48)
                    }
                    // While uncertain only the same unexpired request can go, and only when the answer was lost.
                    .disabled(action.busy || finished || (uncertain && !(failure?.resendable == true && pending?.fresh == true && pending?.matches(plan.body) == true)))
                } footer: {
                    Text("Go back to change anything. Nothing is applied until you confirm.")
                }
            }
        }
        .navigationTitle("Review changes")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Start a new change?", isPresented: $confirmNew, titleVisibility: .visible) {
            Button("Start a new change", role: .destructive) {
                pending = nil
                failure = nil
                retrying = false
                showReview = false
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The earlier apply may already have changed these contacts. Check them first; a new change is reviewed and confirmed again.")
        }
        .confirmationDialog(confirmTitle, isPresented: $confirmApply, titleVisibility: .visible, presenting: plan) { plan in
            Button(applyTitle(plan.draft), role: plan.draft.destructive ? .destructive : nil) { apply(plan) }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text(confirmMessage(plan.draft))
        }
    }

    private var confirmTitle: String { "Apply these changes to \(phrase)?" }

    /// Select-all, enrolment, re-subscribing and anything destructive ask once more.
    private func needsConfirmation(_ draft: ContactBulkDraft) -> Bool {
        allMatching || draft.destructive || draft.consequential
    }

    private func confirmMessage(_ draft: ContactBulkDraft) -> String {
        var parts: [String] = []
        if allMatching { parts.append("This applies to every contact matching the search when it runs, so the number can differ.") }
        if !draft.addCampaigns.isEmpty { parts.append("A running campaign can start emailing them.") }
        if draft.subscription == .subscribe { parts.append("Campaigns may email them again.") }
        if draft.destructive { parts.append("Removed memberships, labels and deleted or renamed field values can't be undone from here.") }
        return parts.joined(separator: " ")
    }

    private func applyTitle(_ draft: ContactBulkDraft) -> String {
        let changes = summaryLines(draft).count
        return "Apply \(changes) change\(changes == 1 ? "" : "s") to \(total.formatted())"
    }

    // MARK: Summary text

    private struct Line {
        let text: String
        let symbol: String
        var destructive = false
    }

    private func summaryLines(_ draft: ContactBulkDraft) -> [Line] {
        var out: [Line] = []
        if !draft.addCampaigns.isEmpty {
            let skip = draft.skipActive ? ", skipping people another campaign is emailing" : ""
            out.append(Line(text: "Add to \(list(names(draft.addCampaigns, campaign: true)))\(skip)", symbol: "paperplane"))
        }
        if !draft.removeCampaigns.isEmpty {
            out.append(Line(text: "Remove from \(list(names(draft.removeCampaigns, campaign: true)))", symbol: "minus.circle", destructive: true))
        }
        if !draft.addLabels.isEmpty {
            out.append(Line(text: "Add labels \(list(names(draft.addLabels, campaign: false)))", symbol: "tag"))
        }
        if !draft.removeLabels.isEmpty {
            out.append(Line(text: "Remove labels \(list(names(draft.removeLabels, campaign: false)))", symbol: "tag.slash", destructive: true))
        }
        switch draft.subscription {
        case .leave: break
        case .subscribe: out.append(Line(text: "Mark subscribed", symbol: "envelope.badge"))
        case .unsubscribe: out.append(Line(text: "Unsubscribe", symbol: "envelope.badge.shield.half.filled", destructive: true))
        }
        for change in draft.fields where change.problem == nil {
            out.append(Line(text: change.sentence, symbol: change.kind.symbol, destructive: change.kind != .set))
        }
        return out
    }

    private func effectNotes(_ draft: ContactBulkDraft) -> [String] {
        var out: [String] = []
        if !draft.addCampaigns.isEmpty {
            out.append("Adding enrols them as leads. A running campaign emails new leads on its schedule; unsubscribed and suppressed contacts are never emailed. People already in a campaign stay as they are, and one a linked segment added becomes hand-added.")
            if draft.skipActive { out.append("Anyone pending, active or paused in another live campaign is left out and stays as they were.") }
        }
        if !draft.removeCampaigns.isEmpty {
            out.append("Removing stops their sequence in that campaign and keeps a linked segment from adding them back. It doesn't delete the contacts.")
        }
        if !draft.removeLabels.isEmpty { out.append("Labels come off these contacts. The labels themselves stay.") }
        if draft.subscription == .subscribe {
            out.append("Only subscribe people who agreed to hear from you. Addresses on the suppression list stay suppressed.")
        }
        if draft.subscription == .unsubscribe { out.append("Unsubscribed contacts aren't emailed by campaigns.") }
        if draft.fields.contains(where: { $0.kind != .set }) {
            out.append("Deleted field values, and values replaced by a rename, can't be restored.")
        }
        return out
    }

    private var labelOptions: [ContactBulkOption] {
        categories.map { ContactBulkOption(id: $0.id, title: $0.title ?? "Untitled", color: ContactColor.dot($0.color, seed: $0.id)) }
    }

    private var campaignOptions: [ContactBulkOption] {
        var seen = Set<String>()
        return (campaignChoices.items + campaigns).filter { seen.insert($0.id).inserted }.map(ContactBulkOption.init(campaign:))
    }

    private func names(_ ids: Set<String>, campaign: Bool) -> [String] {
        if campaign {
            let known = Dictionary(campaignOptions.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
            return ids.map { known[$0] ?? "A campaign" }.sorted()
        }
        let known = Dictionary(categories.map { ($0.id, $0.title ?? "Untitled") }, uniquingKeysWith: { first, _ in first })
        return ids.map { known[$0] ?? "A label" }.sorted()
    }

    private func list(_ names: [String]) -> String {
        names.count <= 3 ? names.joined(separator: ", ") : names.prefix(3).joined(separator: ", ") + " and \(names.count - 3) more"
    }

    // MARK: Actions

    private func loadCampaignChoices() async {
        guard access.campaigns else { return }
        await campaignChoices.load(env.session, seed: campaigns)
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let from = draft.fields.firstIndex(where: { $0.id == id }) else { return }
        let to = from + offset
        guard draft.fields.indices.contains(to) else { return }
        withAnimation(.snappy) { draft.fields.swapAt(from, to) }
    }

    private func requestClose() {
        guard !action.busy else { return }
        if draft.touched && !scopeLost { confirmDiscard = true } else { dismiss() }
    }

    private func review() {
        guard draft.problems.isEmpty, access.write else { return }
        plan = Plan(draft: draft, body: draft.body(ids: ids, selection: selection))
        showReview = true
    }

    /// The workspace, member or access changed: the draft is void and nothing waits to be sent.
    private func checkScope() {
        guard let opened, !opened.current(env.session) else { return }
        guard !finished else { return }
        draft = ContactBulkDraft()
        plan = nil
        showReview = false
        confirmApply = false
        confirmDiscard = false
        // An uncertain apply stays on record so the closed sheet still says it may have changed contacts.
        if !uncertain {
            pending = nil
            failure = nil
        }
        fieldNames.reset()
        campaignChoices.reset()
        scopeLost = true
    }

    private func apply(_ plan: Plan) {
        guard !action.busy, !finished else { return }
        guard let opened, opened.current(env.session) else {
            checkScope()
            return
        }
        let intent: ContactBulkIntent
        if let pending, uncertain {
            // An uncertain apply is never silently replaced by a changed or expired one.
            guard pending.matches(plan.body) else { keepUncertain(ContactKeyedError.changed.localizedDescription); return }
            guard pending.fresh else { keepUncertain(ContactKeyedError.expired.localizedDescription); return }
            intent = pending
        } else {
            do {
                intent = try ContactBulkIntent.make(plan.body, session: env.session, identity: identity)
            } catch {
                pending = nil
                failure = .moved(error.localizedDescription)
                return
            }
        }
        retrying = uncertain
        pending = intent
        if !uncertain { failure = nil }
        let session = env.session
        let lostText = "Warmbly didn't answer, so the change may or may not have applied. Apply the same change again to ask Warmbly for the first answer, or check a few of these contacts."
        action.run({
            do {
                _ = try await intent.send(session)
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch is CancellationError {
                record(CancellationError(), lostText: lostText)
                throw CancellationError()
            } catch {
                record(error, lostText: lostText)
                if case .moved? = failure { checkScope() }
                return
            }
            pending = nil
            failure = nil
            retrying = false
            finished = true
            if let onApplied { await onApplied() }
            dismiss()
        }, in: intent.owner.orgID)
    }

    /// Records how an apply failed; a refusal made before the key was read keeps an earlier uncertainty.
    private func record(_ error: Error, lostText: String) {
        let outcome = ContactKeyedPost.classify(error, lostText: lostText)
        if !outcome.uncertain, retrying, !ContactKeyedPost.answersForKey(error) {
            keepUncertain(outcome.message)
            return
        }
        if !outcome.uncertain { pending = nil }
        retrying = false
        failure = outcome
    }

    private func keepUncertain(_ text: String) {
        let base: ContactKeyedFailure
        if let failure, failure.uncertain { base = failure } else { base = .unknown(text) }
        failure = base.with("\(text) \(ContactKeyedPost.earlier)")
    }
}

extension ContactBulkOption {
    /// The one mapping from a campaign to a picker row, so the list and the summary read the same name.
    init(campaign: ContactMiniCampaign) {
        let name = campaign.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.init(id: campaign.id, title: name.isEmpty ? "Campaign" : name, color: nil)
    }
}

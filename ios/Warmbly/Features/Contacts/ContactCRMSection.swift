import SwiftUI

// MARK: - Conversation context

/// The inbox conversation a detail was opened from; set only by the Unibox contact panel so attribution is never guessed.
struct ContactConversationContext: Equatable, Sendable {
    /// The connected mailbox (`email_accounts.id`) holding the conversation.
    var mailboxID: String
    var mailboxEmail: String?
    var threadID: String
}

extension EnvironmentValues {
    @Entry var contactConversation: ContactConversationContext? = nil
}

// MARK: - Deals and tasks

/// The contact's deals (`GET /contacts/:id/deals`) and paged tasks (`POST /crm/tasks/search`); writes need Manage contacts.
struct ContactDealsSection: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.contactConversation) private var conversation
    let store: ContactDetailStore

    @State private var directory = CRMDirectory()
    @State private var provider: String?
    @State private var appeared = false
    @State private var actionError: String?
    @State private var changingTask: String?

    private var deals: ContactFeed<ContactDeal> { store.deals }
    private var tasks: ContactFeed<WorkspaceDocument> { store.tasks }
    private var canManage: Bool { ContactAccess.canManage(env.session) && store.unavailable == nil }
    private var contact: Contact { store.contact }
    private var external: Bool { CRMProviderName.isExternal(provider) }

    var body: some View {
        Group {
            if !ContactAccess.canView(env.session) {
                ContactSectionLocked()
            } else if let gone = store.unavailable {
                ContactSectionGone(message: gone)
            } else if (deals.loading && !deals.loaded) || (tasks.loading && !tasks.loaded && !deals.loaded) {
                ScrollView { SkeletonRows(rows: 4) }
            } else {
                list
            }
        }
        .task {
            if !store.deals.loaded { await store.loadDeals(env) }
            if !store.tasks.loaded { await store.loadTasks(env) }
        }
        .task(id: env.session.shellIdentity) { await loadContext() }
        .onAppear {
            // Back from a deal or task screen: what was changed there is read again.
            if appeared { Task { await reload() } }
            appeared = true
        }
        .onChange(of: env.realtime.pulse(for: .crm)) {
            Task { await reload() }
        }
        .alert("Couldn't change the task", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private func reload() async {
        await store.loadDeals(env)
        await store.loadTasks(env)
    }

    /// Stage names and the CRM mode, read once per sign-in and workspace.
    private func loadContext() async {
        let owner = env.session.workspaceOwner
        let settings: CRMSettingsSummary? = try? await env.api.get("crm/settings")
        let loaded = await CRMDirectory.load(env.api)
        guard !Task.isCancelled, owner == env.session.workspaceOwner else { return }
        provider = settings?.provider
        directory = loaded
    }

    private var list: some View {
        List {
            dealsSection
            tasksSection
        }
        .contactListChrome()
        .refreshable { await reload() }
    }

    // MARK: Deals

    @ViewBuilder
    private var dealsSection: some View {
        Section {
            if deals.unavailable {
                Label(deals.error ?? String(localized: "Deals aren't available to you."), systemImage: "lock")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .contactRowChrome()
            } else {
                if let error = deals.error {
                    ContactRefreshBanner(message: error) { await store.loadDeals(env) }
                }
                if deals.loaded, deals.rows.isEmpty, deals.error == nil {
                    Text("No deals linked to this contact yet.")
                        .font(.subheadline)
                        .foregroundStyle(WTheme.inkSecondary)
                        .contactRowChrome()
                }
                ForEach(deals.rows) { deal in
                    NavigationLink {
                        CRMRecordDetails(kind: .deals, id: deal.id)
                    } label: {
                        ContactDealRow(deal: deal, stage: deal.stageID.map { directory.stage($0) })
                    }
                    .contactRowChrome()
                }
                if canManage {
                    NavigationLink {
                        CRMRecordEditor(kind: .deals, defaults: dealDefaults, context: dealContext) {
                            Task { @MainActor in await store.loadDeals(env) }
                        }
                    } label: {
                        Label("New deal for \(contact.displayName)", systemImage: "plus.circle")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WTheme.accent)
                    }
                    .contactRowChrome()
                }
            }
        } header: {
            sectionHeader("Deals", count: deals.loaded && !deals.unavailable ? deals.rows.count : nil)
        } footer: {
            if external, let provider {
                Text("Deals and tasks live in \(CRMProviderName.label(provider)). Changes made here are made there too.")
                    .font(.footnote)
            }
        }
    }

    /// A new deal starts linked to this contact and named for their company; attribution comes only from the open conversation.
    private var dealDefaults: WorkspaceDocument {
        var defaults: WorkspaceDocument = ["contact_id": .string(contact.id)]
        let company = (contact.company ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        defaults["name"] = .string(company.isEmpty ? contact.displayName : company)
        guard let attribution = conversationAttribution else { return defaults }
        defaults["source_mailbox_id"] = .string(attribution.mailboxID)
        if let campaign = attribution.campaign { defaults["campaign_id"] = .string(campaign.id) }
        return defaults
    }

    /// The conversation's mailbox, and its one campaign when the contact is in exactly one. Only for members who can read both pickers.
    private var conversationAttribution: (mailboxID: String, mailboxEmail: String?, campaign: ContactMiniCampaign?, campaignCount: Int)? {
        guard let conversation, !conversation.mailboxID.isEmpty, env.session.can(.viewCampaigns) else { return nil }
        let campaigns = (contact.campaigns ?? []).filter { !$0.id.isEmpty }
        return (conversation.mailboxID, conversation.mailboxEmail, campaigns.count == 1 ? campaigns[0] : nil, campaigns.count)
    }

    private var dealContext: CRMEditorContext {
        var lines = [String(localized: "This deal is linked to \(affectedName) only.")]
        if let attribution = conversationAttribution {
            let mailbox = attribution.mailboxEmail.map { "\($0)" } ?? String(localized: "this conversation's mailbox")
            lines.append(String(localized: "Mailbox is prefilled with \(mailbox), which holds this conversation."))
            if let campaign = attribution.campaign {
                lines.append(String(localized: "Campaign is prefilled with \(campaign.name ?? "their campaign"), the only campaign this contact is in."))
            } else if attribution.campaignCount > 1 {
                lines.append(String(localized: "This contact is in \(attribution.campaignCount) campaigns, so none is chosen. Pick the one that led to this deal, if any."))
            }
            lines.append(String(localized: "Review, change or clear either before saving."))
        }
        if external, let provider { lines.append(String(localized: "It is created in \(CRMProviderName.label(provider)).")) }
        return CRMEditorContext(contactID: contact.id, contactName: affectedName, note: lines.joined(separator: " "))
    }

    private var taskContext: CRMEditorContext {
        var note = String(localized: "This task is linked to \(affectedName) only.")
        if external { note += " " + String(localized: "It is created in \(CRMProviderName.label(provider)).") }
        return CRMEditorContext(contactID: contact.id, contactName: affectedName, note: note)
    }

    private var affectedName: String {
        if contact.hasName, let email = contact.email, !email.isEmpty { return "\(contact.displayName) (\(email))" }
        return contact.displayName
    }

    // MARK: Tasks

    @ViewBuilder
    private var tasksSection: some View {
        Section {
            if tasks.unavailable {
                Label(tasks.error ?? String(localized: "Tasks aren't available to you."), systemImage: "lock")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .contactRowChrome()
            } else {
                if let error = tasks.error {
                    ContactRefreshBanner(message: error) { await store.loadTasks(env) }
                }
                if tasks.loading, !tasks.loaded {
                    HStack { Spacer(); ProgressView().controlSize(.small); Spacer() }
                        .contactRowChrome()
                } else if tasks.loaded, tasks.rows.isEmpty, tasks.error == nil {
                    Text(store.tasksIncludeDone ? "No tasks linked to this contact." : "No open tasks for this contact.")
                        .font(.subheadline)
                        .foregroundStyle(WTheme.inkSecondary)
                        .contactRowChrome()
                }
                ForEach(tasks.rows, id: \.recordID) { task in
                    taskRow(task)
                }
                if tasks.hasMore {
                    loadMoreRow(error: tasks.moreError) { await store.loadTasks(env, more: true) }
                }
                if canManage {
                    NavigationLink {
                        CRMRecordEditor(kind: .tasks, defaults: ["contact_id": .string(contact.id)], context: taskContext) {
                            Task { @MainActor in await store.loadTasks(env) }
                        }
                    } label: {
                        Label("New task for \(contact.displayName)", systemImage: "plus.circle")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WTheme.accent)
                    }
                    .contactRowChrome()
                }
                Toggle("Show completed and cancelled", isOn: Binding(
                    get: { store.tasksIncludeDone },
                    set: { on in Task { await store.showDoneTasks(on, env) } }
                ))
                .font(.subheadline)
                .tint(WTheme.accent)
                .contactRowChrome()
            }
        } header: {
            sectionHeader("Tasks", count: nil)
        }
    }

    private func taskRow(_ task: WorkspaceDocument) -> some View {
        let done = ["completed", "cancelled"].contains(task.text("status"))
        let due = CRMFilterBody.date(task["due_date"])
        let overdue = !done && (due.map { $0 < .now } ?? false)
        var parts = [task.text("priority").workspaceLabel, task.text("type")]
        if let due { parts.append((overdue ? String(localized: "Overdue, due ") : String(localized: "Due ")) + due.formatted(date: .abbreviated, time: .shortened)) }
        if !task.text("assigned_to").isEmpty { parts.append(directory.member(task.text("assigned_to"))) }
        let busy = changingTask == task.recordID
        return NavigationLink {
            CRMRecordDetails(kind: .tasks, id: task.recordID)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(done ? WTheme.positive : (overdue ? WTheme.negative : WTheme.inkTertiary))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.displayTitle.isEmpty ? String(localized: "Untitled task") : task.displayTitle)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(done ? WTheme.inkSecondary : WTheme.ink)
                        .strikethrough(task.text("status") == "completed")
                        .lineLimit(2)
                    let line = parts.filter { !$0.trimmedField.isEmpty }.joined(separator: " · ")
                    if !line.isEmpty {
                        Text(line)
                            .font(.system(size: 12.5))
                            .foregroundStyle(overdue ? WTheme.negative : WTheme.inkSecondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if busy { ProgressView().controlSize(.small) } else {
                    Text(task.text("status").workspaceLabel)
                        .font(WFont.meta(11, weight: .medium))
                        .foregroundStyle(WTheme.inkTertiary)
                }
            }
            .padding(.vertical, 6)
        }
        .contactRowChrome()
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if canManage, !busy {
                Button {
                    Task { await setStatus(task, done ? "pending" : "completed") }
                } label: {
                    Label(done ? "Reopen" : "Complete", systemImage: done ? "arrow.uturn.backward" : "checkmark")
                }
                .tint(done ? WTheme.paused : WTheme.positive)
            }
        }
        .contextMenu {
            if canManage, !busy {
                Button(done ? "Reopen task" : "Mark complete", systemImage: done ? "arrow.uturn.backward" : "checkmark.circle") {
                    Task { await setStatus(task, done ? "pending" : "completed") }
                }
            }
        }
    }

    private func setStatus(_ task: WorkspaceDocument, _ status: String) async {
        guard changingTask == nil else { return }
        changingTask = task.recordID
        defer { changingTask = nil }
        do {
            try await store.setTaskStatus(env, task: task, status: status)
        } catch {
            guard !ContactAccess.isAbandoned(error) else { return }
            actionError = error.localizedDescription
                + (external ? " " + String(localized: "Check the task in \(CRMProviderName.label(provider)) before trying again.") : "")
        }
    }

    private func sectionHeader(_ title: LocalizedStringKey, count: Int?) -> some View {
        HStack {
            Text(title)
            if let count { Text(count.formatted()).monospacedDigit() }
        }
        .font(WFont.meta(10, weight: .semibold))
        .textCase(.uppercase)
        .tracking(1.2)
        .foregroundStyle(WTheme.inkTertiary)
    }
}

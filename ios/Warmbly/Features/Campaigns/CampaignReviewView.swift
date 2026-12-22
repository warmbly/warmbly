import SwiftUI

/// Review: approval, split, skips and first-email AI copy; `stepID` is the email step shown first per lead.
struct CampaignReviewView: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    var stepID: String?
    @State private var writer = CampaignAIWriter()
    @State private var writeAll: Snapshot?
    @State private var asked: CampaignAIWritePlan?
    @State private var lastChange: String?

    private struct Snapshot: Identifiable {
        let id = UUID()
        let summary: WorkspaceDocument
    }

    private var access: CampaignReviewAccess { CampaignReviewAccess(session: env.session) }
    private var path: String { "campaigns/\(campaignID)/review" }

    var body: some View {
        WorkspaceScreen("Review leads", .init(path)) { page, _ in
            let review = page.root
            let enabled = review.flag("review_leads")
            let counts = review.object("counts")
            if stepID != nil {
                Section {
                    Label("Opening a lead shows the email you came from first.", systemImage: "envelope")
                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            }
            modeSection(enabled: enabled, waiting: counts.int("waiting"))
            leadsSection(review, enabled: enabled, counts: counts)
            readinessSection(review, enabled: enabled)
            if review.object("ai").int("blocks") > 0 { aiSection(review) }
        }
        .safeAreaInset(edge: .bottom) { CampaignAIWriteStatus(writer: writer) }
        .sheet(item: $writeAll) { snapshot in
            CampaignAIWriteAllSheet(campaignID: campaignID, summary: snapshot.summary, writer: writer)
        }
        .confirmationDialog(asked?.title ?? "", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                            titleVisibility: .visible, presenting: asked) { plan in
            Button("Write one pass") {
                asked = nil
                let per = plan.leads > 0 ? plan.estimate.map { $0 / Decimal(plan.leads) } : nil
                writer.start(plan, perLead: per, api: env.api, session: env.session)
            }
            Button("Cancel", role: .cancel) {}
        } message: { plan in Text(plan.message(metered: env.session.aiMetered)) }
        .onChange(of: env.session.currentOrgID) {
            asked = nil
            writeAll = nil
            lastChange = nil
            writer.abandon()
        }
        .onChange(of: env.session.user?.id) { writer.abandon() }
    }

    // MARK: Mode

    @ViewBuilder
    private func modeSection(enabled: Bool, waiting: Int) -> some View {
        Section {
            WorkspaceRow(enabled ? "Approve before sending" : "Leads start on their own",
                         enabled ? "New leads wait here until someone approves them. Follow-ups after the first email go out on their own."
                                 : "Every eligible lead starts on the campaign's schedule. You can still read and personalize each lead's emails.",
                         symbol: enabled ? "checkmark.shield" : "paperplane")
            if enabled {
                if access.turnOff {
                    WorkspaceButton("Turn off review", confirmation: waiting > 0
                        ? "Turn review off? Every lead waiting now is approved and starts on schedule: \(CampaignReview.plural(waiting, "lead")) at the last count, plus any that started waiting since."
                        : "Turn review off? Any lead waiting for approval is approved and starts on schedule, and new leads start without approval.") {
                        let result = try await env.api.change(.put, path, ["enabled": .bool(false)]).record
                        lastChange = "Review is off. \(CampaignReview.plural(result.int("released"), "lead")) approved."
                    }
                } else if access.manage {
                    Text("Turning review off approves every waiting lead, which also needs the Send campaigns permission.")
                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            } else if access.manage {
                WorkspaceButton("Require approval",
                                confirmation: "Hold every lead not yet emailed for approval? Nothing new is sent to them until someone approves.") {
                    let result = try await env.api.change(.put, path, ["enabled": .bool(true)]).record
                    lastChange = "Review is on. \(CampaignReview.plural(result.int("held"), "lead")) \(result.int("held") == 1 ? "waits" : "wait") for approval."
                }
            }
            if let lastChange {
                Text(lastChange).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        }
    }

    // MARK: Leads

    @ViewBuilder
    private func leadsSection(_ review: WorkspaceDocument, enabled: Bool, counts: WorkspaceDocument) -> some View {
        let waiting = counts.int("waiting")
        let statuses = (enabled || waiting > 0 ? ["waiting"] : []) + ["ready", "held", "started", "all"]
        Section {
            if counts["total"] != nil, counts.int("total") == 0 {
                Text("No leads yet. Add leads, then read each one's emails here before they go out.")
                    .foregroundStyle(WTheme.inkSecondary)
            } else {
                ForEach(statuses, id: \.self) { status in
                    let key = status == "all" ? "total" : status
                    // A count the server did not send is unknown, never zero.
                    let value = counts[key] == nil ? "Not available" : counts.int(key).formatted()
                    if access.readLeads {
                        NavigationLink {
                            ReviewLeads(campaignID: campaignID, status: status, review: enabled, stepID: stepID, summary: review, writer: writer)
                        } label: {
                            LabeledContent(CampaignReview.status(status), value: value)
                        }
                    } else {
                        LabeledContent(CampaignReview.status(status), value: value)
                    }
                }
                if counts.int("personalized") > 0 {
                    LabeledContent("Personalized emails", value: counts.int("personalized").formatted())
                }
            }
            if enabled, waiting > 0, access.approve {
                WorkspaceButton("Approve all waiting leads", symbol: "checkmark.circle",
                                confirmation: "Approve every lead waiting for review now? \(CampaignReview.plural(waiting, "lead")) were waiting at the last count, and any that started waiting since are included. Their first emails go out on schedule.") {
                    let result = try await env.api.change(.post, "\(path)/approve", ["all": .bool(true)]).record
                    lastChange = "\(CampaignReview.plural(result.int("released"), "lead")) approved."
                }
            }
        } header: {
            Text("Leads")
        } footer: {
            if !access.readLeads { Text("Opening each lead needs the View contacts permission.") }
        }
    }

    // MARK: Readiness

    @ViewBuilder
    private func readinessSection(_ review: WorkspaceDocument, enabled: Bool) -> some View {
        let errors = review.rows("template_errors")
        let missing = review.rows("missing")
        let unsubscribed = review.int("unsubscribed")
        let undeliverable = review.int("undeliverable")
        Section("Before sending") {
            ForEach(Array(errors.enumerated()), id: \.offset) { _, issue in
                Label("Email \(issue.int("position")) will not render as written: \(issue.text("message")).", systemImage: "exclamationmark.octagon")
                    .foregroundStyle(WTheme.negative)
            }
            ForEach(Array(missing.enumerated()), id: \.offset) { _, gap in
                let line = "\(CampaignReview.plural(gap.int("leads"), "lead")) \(gap.int("leads") == 1 ? "has" : "have") no \(CampaignReview.field(gap.text("field"))), and the emails print it with nothing in its place."
                if access.readLeads {
                    NavigationLink {
                        ReviewLeads(campaignID: campaignID, status: "all", review: enabled, missing: gap.text("field"), stepID: stepID,
                                    summary: review, writer: writer)
                    } label: {
                        Label(line, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                    }
                } else {
                    Label(line, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                }
            }
            if unsubscribed > 0 {
                Label("\(CampaignReview.plural(unsubscribed, "lead")) unsubscribed. Sending skips them.", systemImage: "person.crop.circle.badge.xmark")
                    .foregroundStyle(WTheme.inkSecondary)
            }
            if undeliverable > 0 {
                Label("\(CampaignReview.plural(undeliverable, "address", "addresses")) failed verification. The launch check counts them against the list.",
                      systemImage: "envelope.badge.shield.half.filled")
                    .foregroundStyle(WTheme.inkSecondary)
            }
            if errors.isEmpty, missing.isEmpty, unsubscribed == 0, undeliverable == 0 {
                Label("Every lead not yet emailed has everything its emails print.", systemImage: "checkmark.circle")
                    .foregroundStyle(WTheme.positive)
            }
        }
    }

    // MARK: AI copy

    private func aiSection(_ review: WorkspaceDocument) -> some View {
        let ai = review.object("ai")
        let pending = ai.int("pending"), written = ai.int("written")
        let auto = ai.flag("auto")
        let busy = writer.running || CampaignAIWriteRuns.shared.busy(campaign: campaignID)
        return Section {
            LabeledContent("Written", value: CampaignReview.plural(written, "lead"))
            LabeledContent("Still missing", value: CampaignReview.plural(pending, "lead"))
            if pending > 0 {
                LabeledContent("Estimate for the rest",
                               value: CampaignReview.decimal(ai["estimated_cost_usd"]).map(CampaignReview.money) ?? "Not available")
            }
            Text(Self.aiText(pending: pending, written: written, auto: auto)).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            if pending > 0, !auto, access.writeBulk {
                Button("Write all now…", systemImage: "sparkles") { writeAll = Snapshot(summary: review) }
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
                    .disabled(busy)
                Button("Write the next \(min(CampaignReview.passSize, pending)) leads…", systemImage: "text.badge.plus") {
                    asked = nextPass(ai)
                }
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
                .disabled(busy)
            } else if pending > 0, !access.writeBulk {
                Text("Writing ahead needs the Use AI and Manage campaigns permissions.").font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        } header: {
            Text("AI copy in the first email")
        } footer: {
            Text("Nothing is written by opening Review or scrolling leads. To write for particular leads, select them in a list.")
        }
    }

    private static func aiText(pending: Int, written: Int, auto: Bool) -> String {
        if pending == 0 {
            return written > 0 ? "Written for all \(CampaignReview.plural(written, "lead")) not yet emailed."
                : "Every lead has received the first email, so there is no AI copy left to write."
        }
        if auto {
            return "The campaign is running, so the server writes every lead's AI copy in the background: \(written.formatted()) of \((written + pending).formatted()) done."
        }
        return "Written when each email sends, or ahead of time here: \(written.formatted()) of \((written + pending).formatted()) written so far."
    }

    private func nextPass(_ ai: WorkspaceDocument) -> CampaignAIWritePlan? {
        guard let owner = env.session.workspaceOwner, !ai.text("step_id").isEmpty else { return nil }
        let leads = min(CampaignReview.passSize, ai.int("pending"))
        var plan = CampaignAIWritePlan(campaignID: campaignID, stepID: ai.text("step_id"), scope: .everyone, owner: owner,
                                       leads: leads, estimate: CampaignAIWritePlan.perLead(ai).map { $0 * Decimal(leads) })
        plan.singlePass = true
        return plan
    }
}

/// One review filter's leads, with a selection that never outlives what is on screen.
private struct ReviewLeads: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let status: String
    let review: Bool
    var missing: String = ""
    let stepID: String?
    /// The summary this list was opened from, for the AI estimate.
    let summary: WorkspaceDocument
    let writer: CampaignAIWriter
    @State private var search = ""
    @State private var filter = ""
    @State private var selected = Set<String>()
    /// The rows on screen, so a confirmation is checked against them when answered.
    @State private var loaded: [WorkspaceDocument] = []
    /// The filter `loaded` was freshly read for; nil while the rows shown are older, stale or gone.
    @State private var loadedFor: String?
    @State private var action = WorkspaceAction()
    @State private var asked: Batch?
    @State private var askedWrite: WriteAsk?

    private enum Kind { case approve, reopen }

    /// One confirmed approve or reopen: exactly these leads, for this filter, member, access and workspace.
    private struct Batch: Identifiable {
        let id = UUID()
        let kind: Kind
        let ids: [String]
        let owner: WorkspaceOwner
        let filter: String
        let access: String
    }

    /// The AI write question with the filter and access it was asked under.
    private struct WriteAsk {
        let plan: CampaignAIWritePlan
        let filter: String
        let access: String
    }

    private var path: String { "campaigns/\(campaignID)/review" }
    private var access: CampaignReviewAccess { CampaignReviewAccess(session: env.session) }
    private var filterKey: String { "\(status)|\(filter)|\(missing)" }
    private var query: WorkspaceQuery { .init("\(path)/leads", query: ["status": status, "q": filter, "missing": missing]) }
    /// The rows on screen answer the search as typed now, freshly read; a pending debounce counts as not yet.
    private var freshlyShown: Bool { loadedFor == filterKey && search.trimmedField == filter }
    private var canApprove: Bool { access.approve }
    private var canReopen: Bool { review && access.manage }
    private var canWrite: Bool { access.writeBulk && summary.object("ai").int("blocks") > 0 && !summary.object("ai").text("step_id").isEmpty }
    private var canSelect: Bool { canApprove || canReopen || canWrite }

    private var title: String {
        missing.isEmpty ? CampaignReview.status(status) : "No \(CampaignReview.field(missing))"
    }

    /// Selected leads on screen that the action applies to, sorted so the request is the one confirmed.
    private func eligible(_ kind: Kind) -> [String] {
        loaded.filter { selected.contains($0.text("contact_id")) && $0.text("status") == (kind == .approve ? "waiting" : "ready") }
            .map { $0.text("contact_id") }.sorted()
    }

    private var writable: [String] {
        loaded.filter { selected.contains($0.text("contact_id")) && $0.text("status") != "started" }.map { $0.text("contact_id") }.sorted()
    }

    var body: some View {
        WorkspaceScreen(title, query) { page, load in
            let rows = page.rows
            let order = rows.map { $0.text("contact_id") }
            // Rows of an earlier query, or kept up after a failed reload, are shown but never acted on.
            let current = load.loadedQuery == query && !load.isStale
            Section {
                Text(Self.shown(rows.count, more: !page.next.isEmpty, filtered: !filter.isEmpty || !missing.isEmpty))
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            .onChange(of: [current ? filterKey : ""] + rows.map { $0.text("contact_id") + ":" + $0.text("status") }, initial: true) {
                loaded = current ? rows : []
                loadedFor = current ? filterKey : nil
                // A lead no longer listed (approved, removed, refreshed away) leaves the selection.
                selected.formIntersection(current ? order : [])
            }
            .onDisappear {
                // The page was cleared (refused, signed out, new query): nothing it showed stays actionable.
                loaded = []
                loadedFor = nil
                selected.removeAll()
            }
            WorkspaceRows(rows, empty: emptyText) { lead in row(lead, order: order) }
        }
        .searchable(text: $search, prompt: "Name, email or company")
        .task(id: search) {
            do {
                try await Task.sleep(for: .milliseconds(300))
                filter = search.trimmedField
            } catch {}
        }
        .onChange(of: search) {
            // Rows picked under the old results never carry over, even before the new search runs.
            selected.removeAll()
            asked = nil
            askedWrite = nil
        }
        // Above the keyboard too, so the selection and the writer's progress stay readable while searching.
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                CampaignAIWriteStatus(writer: writer)
                if canSelect {
                    HStack(spacing: 8) { selectionBar }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 48)
                        .background(.bar)
                }
            }
        }
        .confirmationDialog(asked.map(Self.question) ?? "", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                            titleVisibility: .visible, presenting: asked) { batch in
            Button(batch.kind == .approve ? "Approve" : "Return to review") { perform(batch) }
            Button("Cancel", role: .cancel) {}
        } message: { batch in
            Text(batch.kind == .approve
                 ? "Their first emails go out on the campaign's schedule. Leads no longer waiting are left as they are."
                 : "Nothing is sent to them until someone approves them again. Leads already emailed are left as they are.")
        }
        .confirmationDialog(askedWrite?.plan.title ?? "", isPresented: Binding(get: { askedWrite != nil }, set: { if !$0 { askedWrite = nil } }),
                            titleVisibility: .visible, presenting: askedWrite) { ask in
            Button("Write AI copy") { startWrite(ask) }
            Button("Cancel", role: .cancel) {}
        } message: { ask in Text(ask.plan.message(metered: env.session.aiMetered)) }
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) { dropSelection() }
        .onChange(of: env.session.shellIdentity) { dropSelection() }
    }

    private var emptyText: String {
        if !filter.isEmpty { return "No leads match your search." }
        if status == "waiting" { return "Nobody is waiting for review." }
        return "No leads here."
    }

    private static func shown(_ count: Int, more: Bool, filtered: Bool) -> String {
        let base = "\(CampaignReview.plural(count, "lead")) loaded\(more ? ", more below" : "")."
        return filtered ? base + " Campaign counts do not cover this search or filter." : base
    }

    private static func question(_ batch: Batch) -> String {
        let n = CampaignReview.plural(batch.ids.count, "lead")
        return batch.kind == .approve ? "Approve \(n)?" : "Return \(n) to review?"
    }

    private func dropSelection() {
        selected.removeAll()
        asked = nil
        askedWrite = nil
    }

    @ViewBuilder
    private var selectionBar: some View {
        if selected.isEmpty {
            Button("Select all loaded") {
                guard freshlyShown else { return }
                selected = Set(loaded.map { $0.text("contact_id") })
            }
            .disabled(loaded.isEmpty || !freshlyShown)
        } else {
            Button("Clear") { selected.removeAll() }
        }
        Spacer()
        Text("\(selected.count.formatted()) selected").font(.footnote.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
        Spacer()
        Menu {
            if canApprove {
                let ids = eligible(.approve)
                Button("Approve \(CampaignReview.plural(ids.count, "waiting lead"))", systemImage: "checkmark.circle") { ask(.approve, ids) }
                    .disabled(ids.isEmpty)
            }
            if canReopen {
                let ids = eligible(.reopen)
                Button("Return \(CampaignReview.plural(ids.count, "ready lead")) to review", systemImage: "arrow.uturn.backward") { ask(.reopen, ids) }
                    .disabled(ids.isEmpty)
            }
            if canWrite {
                let ids = writable
                Button("Write AI copy for \(CampaignReview.plural(ids.count, "lead"))", systemImage: "sparkles") { askWrite(ids) }
                    .disabled(ids.isEmpty || writer.running || CampaignAIWriteRuns.shared.busy(campaign: campaignID))
            }
        } label: {
            Label("Actions", systemImage: "ellipsis.circle")
        }
        .disabled(selected.isEmpty || action.busy || !freshlyShown)
    }

    private func row(_ lead: WorkspaceDocument, order: [String]) -> some View {
        let id = lead.text("contact_id")
        let name = CampaignReview.name(lead)
        var facts = [lead.text("email"), lead.text("company")].filter { !$0.isEmpty }
        if !lead.strings("missing").isEmpty { facts.append("No \(CampaignReview.fields(lead.strings("missing")))") }
        if lead.int("personalized") > 0 { facts.append("\(lead.int("personalized")) personalized") }
        return HStack(spacing: 4) {
            if canSelect {
                Button {
                    if !selected.insert(id).inserted { selected.remove(id) }
                } label: {
                    Image(systemName: selected.contains(id) ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected.contains(id) ? WTheme.accent : WTheme.inkTertiary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Select \(name)")
                .accessibilityAddTraits(selected.contains(id) ? .isSelected : [])
            }
            NavigationLink {
                CampaignLeadReview(campaignID: campaignID, contactID: id, review: review, stepID: stepID, order: order)
            } label: {
                WorkspaceRow(name, facts.joined(separator: " · "), value: CampaignReview.status(lead.text("status")))
            }
        }
    }

    private func ask(_ kind: Kind, _ ids: [String]) {
        guard !ids.isEmpty, freshlyShown, let owner = env.session.workspaceOwner else { return }
        asked = Batch(kind: kind, ids: ids, owner: owner, filter: filterKey, access: env.session.shellIdentity)
    }

    private func askWrite(_ ids: [String]) {
        let ai = summary.object("ai")
        guard !ids.isEmpty, freshlyShown, let owner = env.session.workspaceOwner else { return }
        let charged = min(ids.count, max(ai.int("pending"), 0))
        let plan = CampaignAIWritePlan(campaignID: campaignID, stepID: ai.text("step_id"), scope: .selected(ids), owner: owner,
                                       leads: ids.count, estimate: CampaignAIWritePlan.perLead(ai).map { $0 * Decimal(charged) })
        askedWrite = WriteAsk(plan: plan, filter: filterKey, access: env.session.shellIdentity)
    }

    /// The answer counts only if the member, access, workspace, filter, freshly shown rows and exact leads are what was confirmed.
    private func current(_ owner: WorkspaceOwner, filter key: String, access: String, ids: [String], now: [String]) -> Bool {
        owner == env.session.workspaceOwner && !env.session.isSwitchingOrganization && access == env.session.shellIdentity
            && key == filterKey && freshlyShown && ids == now
    }

    private func perform(_ batch: Batch) {
        asked = nil
        guard current(batch.owner, filter: batch.filter, access: batch.access, ids: batch.ids, now: eligible(batch.kind)) else {
            action.error = "The selection, filter or the leads' review status changed after you were asked, so nothing was done. Check the selection and try again."
            return
        }
        let verb = batch.kind == .approve ? "approve" : "reopen"
        let key = batch.kind == .approve ? "released" : "held"
        action.run({
            var moved = 0
            var done: [String] = []
            do {
                for part in CampaignReview.chunks(batch.ids) {
                    let result = try await env.api.change(.post, "\(path)/\(verb)", ["contact_ids": .strings(part)]).record
                    moved += result.int(key)
                    done += part
                }
            } catch {
                selected.subtract(done)
                guard !done.isEmpty else { throw error }
                throw WorkspaceIssue("\(CampaignReview.plural(moved, "lead")) \(batch.kind == .approve ? "approved" : "returned to review") before this stopped: \(error.localizedDescription)")
            }
            selected.subtract(batch.ids)
            let skipped = batch.ids.count - moved
            let did = batch.kind == .approve ? "approved" : "returned to review"
            action.notice = "\(CampaignReview.plural(moved, "lead")) \(did)."
                + (skipped > 0 ? " \(CampaignReview.plural(skipped, "lead")) had already changed and \(skipped == 1 ? "was" : "were") left as \(skipped == 1 ? "it was" : "they were")." : "")
        }, in: batch.owner.orgID)
    }

    private func startWrite(_ ask: WriteAsk) {
        askedWrite = nil
        let plan = ask.plan
        guard case .selected(let ids) = plan.scope,
              current(plan.owner, filter: ask.filter, access: ask.access, ids: ids, now: writable) else {
            action.error = "The selection or the leads changed after you were asked, so nothing was written. Check the selection and try again."
            return
        }
        writer.start(plan, perLead: CampaignAIWritePlan.perLead(summary.object("ai")), api: env.api, session: env.session)
    }
}

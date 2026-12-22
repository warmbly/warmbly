import Charts
import Combine
import SwiftUI
import UIKit

struct FormsView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var search = ""
    @State private var status = ""
    @State private var label = ""
    @State private var sort: Sort = .created
    @State private var ascending = false
    @State private var creating = false
    @State private var newName = ""
    @State private var opened: String?
    @State private var openedTab: FormTab = .build
    @State private var action = WorkspaceAction()
    @State private var selecting = false
    @State private var selected = Set<String>()
    @State private var pending: Ask?
    /// The run in flight, kept until it ends or stops for a sign-in that was declined.
    @State private var running: FormBulkRun?
    @State private var result: FormBulkRun?
    /// The rows last read, so a confirmation is checked against the forms as they are now.
    @State private var rows: [WorkspaceDocument] = []
    /// The forms the list shows right now; nothing hidden by search or filters stays selected.
    @State private var shownIDs: [String] = []

    enum Sort: String, CaseIterable, Identifiable {
        case created, name, views, starts, submissions, conversion, identified
        var id: String { rawValue }
        var label: String { self == .created ? "Created" : rawValue.workspaceLabel }
    }

    /// The search and filters a confirmation was asked under.
    private struct Filters: Equatable {
        let search: String
        let status: String
        let label: String
    }

    /// A status change or deletion waiting for confirmation, with exactly what it was asked for.
    private struct Ask: Identifiable {
        let id = UUID()
        let kind: FormBulkKind
        let forms: [WorkspaceDocument]
        let asked: WorkspaceAsk<Void>
        let view: Filters
        /// Set when the forms changed after the first ask, so the member reviews them again.
        var changed: String?
        var single: Bool { forms.count == 1 }
    }

    private var manage: Bool { env.session.canAct(.manageContacts) }
    private var labels: [UserGroup] { env.session.workspaceGroupsLoaded ? env.session.user?.categories ?? [] : [] }
    private var currentView: Filters { Filters(search: search.trimmedField, status: status, label: label) }
    private var paused: Bool { env.session.partnerManaged?.paused == true }

    var body: some View {
        WorkspaceScreen("Forms", .init("forms")) {
            if !env.session.can(.viewContacts) {
                Text("Your role can't view forms.").foregroundStyle(.secondary)
            }
        } content: { page, _ in
            if env.session.can(.viewContacts) {
                listContent(page.rows)
            }
        }
        .searchable(text: $search, prompt: "Search forms")
        .toolbar { toolbar }
        .safeAreaInset(edge: .bottom) { if selecting && manage { selectionBar } }
        .alert("New form", isPresented: $creating) {
            TextField("Name", text: $newName)
            Button("Create") { create(newName) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only your team sees the name. You can change it later.")
        }
        .confirmationDialog(pending.map { title($0) } ?? "", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { ask in
            Button(ask.kind.verb + (ask.single ? "" : " \(ask.forms.count.formatted())"),
                   role: ask.kind == .publish ? nil : .destructive) { confirm(ask) }
            Button("Cancel", role: .cancel) {}
        } message: { ask in
            Text(message(ask))
        }
        .sheet(item: $result) { run in
            NavigationStack {
                FormBulkResultView(run: run, canAct: manage, reselect: reselect) { id in open(id, .build) }
            }
        }
        .navigationDestination(item: $opened) { FormDetailView(formID: $0, tab: openedTab) }
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) { reset() }
        .onChange(of: env.session.user?.id) { reset() }
        .onChange(of: env.session.shellIdentity) { reset() }
        .onChange(of: manage) { if !manage { reset() } }
        .onChange(of: currentView) {
            // A prompt is for the list it was asked in; a new search or filter voids it.
            if pending != nil {
                pending = nil
                action.notice = "The search or filters changed, so nothing was done."
            }
        }
        .onChange(of: action.busy || action.reauth) { settleIfStopped() }
    }

    // MARK: List

    @ViewBuilder private func listContent(_ all: [WorkspaceDocument]) -> some SwiftUI.View {
        let counts = Dictionary(grouping: all, by: { $0.text("status") }).mapValues(\.count)
        let shown = sorted(filtered(all))
        Section {
            FormsSummaryView(rows: all)
        } footer: {
            Text("Starts and identified visitors come from page activity; a dash means it isn't available right now.")
        }
        if paused {
            Section {
                Label("This workspace is paused by the partner that manages it, so forms are read-only.", systemImage: "pause.circle")
                    .font(.footnote)
            }
        }
        FormCopiesSection(jobs: FormCopies.shared.unfinished(FormCopyScope(env.session)), canAct: manage, busy: action.busy,
                          namesakes: { job in all.filter { $0.text("name") == job.name }.count },
                          finish: { finishCopy($0) }, startOver: { startOverCopy($0) }, open: { open($0, .build) })
        Section {
            Picker("Status", selection: $status) {
                Text("All \(all.count.formatted())").tag("")
                ForEach(["published", "draft", "archived"], id: \.self) { value in
                    Text("\(value == "draft" ? "Drafts" : value.workspaceLabel) \((counts[value] ?? 0).formatted())").tag(value)
                }
            }
            .pickerStyle(.menu)
            if !labels.isEmpty || !label.isEmpty { labelFilter }
            sortPicker
        } footer: {
            Text(shown.count == all.count ? "\(all.count.formatted()) forms" : "Showing \(shown.count.formatted()) of \(all.count.formatted()) forms")
        }
        if selecting && manage {
            Section {
                Button(allSelected(shown) ? "Deselect all" : "Select all \(shown.count.formatted()) shown") {
                    if allSelected(shown) { selected.subtract(shown.map(\.recordID)) } else { selected.formUnion(shown.map(\.recordID)) }
                }
                .frame(minHeight: 44)
                .disabled(shown.isEmpty)
            } footer: {
                Text("Only forms shown here stay selected. Changing the search or filters drops the rest.")
            }
        }
        Section {
            WorkspaceRows(shown, empty: all.isEmpty ? "No forms yet. Create one to start capturing leads." : "No forms match this view.") { form in
                if selecting && manage {
                    selectableRow(form)
                } else {
                    listRow(form)
                }
            }
        }
        .onChange(of: all, initial: true) { rows = all }
        .onChange(of: shown.map(\.recordID), initial: true) { _, ids in
            shownIDs = ids
            // Hidden or deleted forms leave the selection, so no action reaches a form you can't see.
            selected.formIntersection(ids)
        }
    }

    private func listRow(_ form: WorkspaceDocument) -> some SwiftUI.View {
        HStack(spacing: 4) {
            NavigationLink { FormDetailView(formID: form.recordID) } label: { row(form) }
            Menu { menu(form) } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Options for \(form.displayTitle)")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if manage {
                Button("Delete", systemImage: "trash", role: .destructive) { ask(.delete, [form]) }
                if form.text("status") != "archived" {
                    Button("Archive", systemImage: "archivebox") { ask(.archive, [form]) }.tint(WTheme.warning)
                }
            }
        }
        .contextMenu { menu(form) }
    }

    // MARK: Filters

    private var labelFilter: some SwiftUI.View {
        Picker(selection: $label) {
            Text("All labels").tag("")
            if !label.isEmpty, !labels.contains(where: { $0.id == label }) { Text("Unavailable label").tag(label) }
            ForEach(labels) { group in Text(group.name ?? "Label").tag(group.id) }
        } label: {
            Label("Label", systemImage: "tag")
        }
        .pickerStyle(.menu)
    }

    private var sortPicker: some SwiftUI.View {
        Picker(selection: Binding(get: { sort }, set: { next in
            if next != sort { ascending = next == .name }
            sort = next
        })) {
            ForEach(Sort.allCases) { Text($0.label).tag($0) }
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .pickerStyle(.menu)
    }

    private func filtered(_ rows: [WorkspaceDocument]) -> [WorkspaceDocument] {
        let term = search.trimmedField
        return rows.filter {
            (status.isEmpty || $0.text("status") == status)
                && (label.isEmpty || $0.strings("category_ids").contains(label))
                && (term.isEmpty || $0.text("name").localizedCaseInsensitiveContains(term))
        }
    }

    /// The sort value; nil sorts last in either direction, since an unknown is neither high nor low.
    private func key(_ form: WorkspaceDocument) -> Double? {
        let metrics = FormListMetrics(form)
        switch sort {
        case .created, .name: return nil
        case .views: return Double(metrics.views)
        case .starts: return metrics.starts.map(Double.init)
        case .submissions: return Double(metrics.submissions)
        case .conversion: return metrics.conversion
        case .identified: return metrics.identified.map(Double.init)
        }
    }

    private func sorted(_ rows: [WorkspaceDocument]) -> [WorkspaceDocument] {
        // Ties fall back to newest first and then the id, so the order never shuffles between reads.
        func tie(_ a: WorkspaceDocument, _ b: WorkspaceDocument) -> Bool {
            let x = FormSubmissionsView.date(a.text("created_at")), y = FormSubmissionsView.date(b.text("created_at"))
            return x != y ? x > y : a.recordID < b.recordID
        }
        return rows.sorted { a, b in
            switch sort {
            case .created:
                let x = FormSubmissionsView.date(a.text("created_at")), y = FormSubmissionsView.date(b.text("created_at"))
                if x != y { return ascending ? x < y : x > y }
                return a.recordID < b.recordID
            case .name:
                let order = a.text("name").localizedStandardCompare(b.text("name"))
                if order != .orderedSame { return ascending ? order == .orderedAscending : order == .orderedDescending }
                return tie(a, b)
            default:
                switch (key(a), key(b)) {
                case let (x?, y?) where x != y: return ascending ? x < y : x > y
                case (.some, nil): return true
                case (nil, .some): return false
                default: return tie(a, b)
                }
            }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker("Order", selection: $ascending) {
                    Text(sort == .name ? "A to Z" : sort == .created ? "Oldest first" : "Lowest first").tag(true)
                    Text(sort == .name ? "Z to A" : sort == .created ? "Newest first" : "Highest first").tag(false)
                }
                NavigationLink { FormsDomainView() } label: { Label("Forms domain", systemImage: "globe") }
            } label: { Label("Options", systemImage: "line.3.horizontal.decrease.circle") }
        }
        if manage {
            ToolbarItem(placement: .primaryAction) {
                Button(selecting ? "Done" : "Select") {
                    if selecting { endSelecting() } else { selecting = true }
                }
                .disabled(running != nil)
            }
            if !selecting {
                ToolbarItem(placement: .primaryAction) {
                    Button("New form", systemImage: "plus") { newName = ""; creating = true }
                }
            }
        }
    }

    // MARK: Selection

    private func allSelected(_ rows: [WorkspaceDocument]) -> Bool {
        !rows.isEmpty && rows.allSatisfy { selected.contains($0.recordID) }
    }

    private func endSelecting() {
        selecting = false
        selected = []
    }

    /// Access, member or workspace changed: nothing chosen before carries over.
    private func reset() {
        endSelecting()
        pending = nil
        result = nil
        running = nil
        FormCopies.shared.prune(FormCopyScope(env.session))
    }

    private func selectableRow(_ form: WorkspaceDocument) -> some SwiftUI.View {
        let on = selected.contains(form.recordID)
        return Button {
            if on { selected.remove(form.recordID) } else { selected.insert(form.recordID) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(on ? WTheme.accentDeep : WTheme.inkSecondary)
                    .accessibilityHidden(true)
                row(form)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(running != nil)
        .accessibilityAddTraits(on ? [.isSelected, .isButton] : .isButton)
    }

    private var selectionBar: some SwiftUI.View {
        let chosen = rows.filter { selected.contains($0.recordID) && shownIDs.contains($0.recordID) }
        return HStack(spacing: 8) {
            Text("\(chosen.count.formatted()) selected").font(.footnote.weight(.semibold)).monospacedDigit()
            Spacer(minLength: 4)
            Menu {
                ForEach([FormBulkKind.publish, .unpublish, .archive], id: \.self) { kind in
                    Button(kind.verb, systemImage: kind.symbol) { ask(kind, chosen) }
                }
                Divider()
                Button("Delete", systemImage: "trash", role: .destructive) { ask(.delete, chosen) }
            } label: {
                Label("Actions", systemImage: "ellipsis.circle").frame(minHeight: 44)
            }
            .disabled(chosen.isEmpty || action.busy || running != nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .glassEffect(in: Capsule())
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    private func reselect(_ ids: [String]) {
        let visible = ids.filter { shownIDs.contains($0) }
        guard manage, !visible.isEmpty else {
            action.notice = "Those forms aren't in this list anymore. Clear the search or filters to see them."
            return
        }
        selecting = true
        selected = Set(visible)
    }

    // MARK: Confirmation

    /// Freezes the forms, member, workspace, access and list view the prompt is about.
    private func ask(_ kind: FormBulkKind, _ forms: [WorkspaceDocument]) {
        guard manage, !action.busy, running == nil else { return }
        let visible = forms.filter { shownIDs.contains($0.recordID) }
        guard !visible.isEmpty else { return }
        pending = Ask(kind: kind, forms: visible, asked: WorkspaceAsk((), message: "", session: env.session), view: currentView)
    }

    private func title(_ ask: Ask) -> String {
        let subject = ask.single ? "\u{201C}\(ask.forms[0].displayTitle)\u{201D}" : "\(ask.forms.count.formatted()) forms"
        return (ask.changed == nil ? "" : "Review again: ") + "\(ask.kind.verb) \(subject)?"
    }

    private func message(_ ask: Ask) -> String {
        var parts: [String] = []
        if let changed = ask.changed { parts.append(changed) }
        let them = ask.single ? "it" : "they"
        switch ask.kind {
        case .publish:
            let blocked = ask.forms.filter { FormValidation.publishProblems($0.rows("fields")).blocking != nil }.count
            parts.append("Anyone with a link or an embed can submit \(ask.single ? "it" : "them").")
            if blocked > 0 { parts.append("\(blocked.formatted()) can't be published yet and will be skipped.") }
        case .unpublish:
            parts.append("Links and embeds stop accepting responses. Submissions are kept.")
        case .archive:
            parts.append("The page\(ask.single ? " goes" : "s go") offline and move\(ask.single ? "s" : "") to Archived. Submissions are kept.")
        case .delete:
            let total = ask.forms.reduce(0) { $0 + $1.int("submissions_count") }
            let live = ask.forms.filter { $0.text("status") == "published" }.count
            parts.append("\(ask.single ? "It" : "They") and \(total.formatted()) submission\(total == 1 ? "" : "s") are deleted for good. Contacts \(them) created are kept.")
            if live > 0 { parts.append(ask.single ? "It is live now; its link stops working." : "\(live.formatted()) are live now; their links stop working.") }
        }
        if drifted(ask) { parts.append("The list just changed. You'll be asked to review before anything happens.") }
        return parts.joined(separator: " ")
    }

    private func drifted(_ ask: Ask) -> Bool {
        let current = Dictionary(rows.map { ($0.recordID, $0) }, uniquingKeysWith: { a, _ in a })
        return ask.forms.contains { form in
            current[form.recordID].map { FormSnapshot.fingerprint($0) != FormSnapshot.fingerprint(form) } ?? true
        }
    }

    /// Checks the prompt is still the member's and the forms are still the ones shown, then runs it once.
    private func confirm(_ ask: Ask) {
        pending = nil
        guard running == nil, !action.busy else { return }
        guard manage, ask.asked.current(env.session) else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        guard ask.view == currentView else {
            action.error = "The search or filters changed, so nothing was done. Choose again if you still want to."
            return
        }
        let current = Dictionary(rows.map { ($0.recordID, $0) }, uniquingKeysWith: { a, _ in a })
        var now: [WorkspaceDocument] = []
        var gone = 0, material = false, moved = false
        for form in ask.forms {
            guard let fresh = current[form.recordID], shownIDs.contains(form.recordID) else { gone += 1; continue }
            now.append(fresh)
            if FormSnapshot.fingerprint(fresh) != FormSnapshot.fingerprint(form) { moved = true }
            if FormSnapshot.materiallyChanged(form, fresh) { material = true }
        }
        selected.formIntersection(shownIDs)
        guard !now.isEmpty else {
            action.error = "\(ask.single ? "That form is" : "Those forms are") no longer in this list, so nothing was done."
            return
        }
        // A deletion that would now remove something different is asked again with the current numbers.
        if gone > 0 || (ask.kind == .delete && material) || (ask.kind == .publish && moved) {
            var notes: [String] = []
            if gone > 0 { notes.append("\(gone.formatted()) of the forms you chose \(gone == 1 ? "is" : "are") gone or hidden now and \(gone == 1 ? "was" : "were") left out.") }
            if material || moved { notes.append("Some forms changed since you chose them; the numbers below are current.") }
            pending = Ask(kind: ask.kind, forms: now, asked: WorkspaceAsk((), message: "", session: env.session),
                          view: currentView, changed: notes.joined(separator: " "))
            return
        }
        start(ask.kind, now, asked: ask.asked)
    }

    private func start(_ kind: FormBulkKind, _ forms: [WorkspaceDocument], asked: WorkspaceAsk<Void>) {
        let run = FormBulkRun(kind: kind, forms: forms, owner: env.session.workspaceOwner)
        running = run
        let session = env.session
        let api = env.api
        action.run({
            do {
                // Checked before every write, including the ones a fresh sign-in resumes.
                try await run.perform(api: api) { asked.current(session) && session.canAct(.manageContacts) }
            } catch {
                // A partial run still refreshes, so the list shows what already changed.
                if !run.changed.isEmpty { NotificationCenter.default.post(name: .workspaceDidChange, object: nil) }
                throw error
            }
            finish(run)
        }, in: asked.org)
    }

    private func finish(_ run: FormBulkRun) {
        guard running === run else { return }
        running = nil
        let settled = run.forms.map(\.recordID).filter { !(run.outcome($0)?.needsAttention ?? true) }
        selected.subtract(settled)
        if selected.isEmpty { selecting = false }
        // Clean single and bulk runs say nothing more; anything else shows each form's outcome.
        if !run.clean { result = run }
    }

    /// A run that stopped for a sign-in the member declined, or never started, reports what it reached.
    private func settleIfStopped() {
        guard let run = running, !action.busy, !action.reauth else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard running === run, !action.busy, !action.reauth else { return }
            running = nil
            guard !run.forms.allSatisfy({ run.outcome($0.recordID) == nil }) else { return }
            if !run.changed.isEmpty { NotificationCenter.default.post(name: .workspaceDidChange, object: nil) }
            selected.subtract(run.changed)
            result = run
        }
    }

    // MARK: Rows

    private func row(_ form: WorkspaceDocument) -> some SwiftUI.View {
        let metrics = FormListMetrics(form)
        let large: Bool = typeSize.isAccessibilitySize
        let status: String = form.text("status")
        let state: String = status == "draft" ? "Draft" : status.workspaceLabel
        let chips: [String] = labelNames(form)
        let trend: [Int]? = large ? nil : metrics.trend.flatMap { days in days.contains { $0 > 0 } ? days : nil }
        let spoken: String = rowSummary(form.displayTitle, state, metrics, chips)
        return HStack(alignment: .center, spacing: 12) {
            FormRowText(title: form.displayTitle, state: state, tone: Self.tone(status), metrics: metrics, chips: chips, large: large)
            Spacer(minLength: 0)
            if let trend { FormSparkline(trend: trend) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private func labelNames(_ form: WorkspaceDocument) -> [String] {
        let ids: [String] = form.strings("category_ids")
        return ids.compactMap { (id: String) -> String? in labels.first(where: { $0.id == id })?.name }
    }

    private func rowSummary(_ title: String, _ state: String, _ metrics: FormListMetrics, _ chips: [String]) -> String {
        var parts: [String] = [title, state]
        parts += metrics.spokenNumbers
        parts.append(metrics.lastSubmissionText)
        parts.append(metrics.trendSummary)
        if !chips.isEmpty { parts.append("Labels: " + chips.joined(separator: ", ")) }
        return parts.joined(separator: ", ")
    }

    static func tone(_ status: String) -> Tone {
        switch status {
        case "published": .emerald
        case "archived": .amber
        default: .slate
        }
    }

    @ViewBuilder private func menu(_ form: WorkspaceDocument) -> some SwiftUI.View {
        Button("Open", systemImage: "hammer") { open(form.recordID, .build) }
        Button("Analytics", systemImage: "chart.bar") { open(form.recordID, .analytics) }
        Button("Submissions", systemImage: "tray.full") { open(form.recordID, .submissions) }
        if form.text("status") == "published",
           let page = FormShareAddress.page(form.text("share_url"), publicID: form.text("public_id")) {
            Button("Copy link", systemImage: "link") { UIPasteboard.general.string = page.absoluteString }
        }
        if manage {
            Divider()
            let status = form.text("status")
            if status == "published" {
                Button("Unpublish", systemImage: "pause.circle") { ask(.unpublish, [form]) }
            } else {
                Button("Publish", systemImage: "paperplane") { ask(.publish, [form]) }
            }
            if status != "archived" {
                Button("Archive", systemImage: "archivebox") { ask(.archive, [form]) }
            }
            Button("Duplicate", systemImage: "plus.square.on.square") { duplicate(form) }
            Button("Delete", systemImage: "trash", role: .destructive) { ask(.delete, [form]) }
        }
    }

    private func open(_ id: String, _ tab: FormTab) {
        guard env.session.can(.viewContacts) else { return }
        openedTab = tab
        opened = id
    }

    private func create(_ name: String) {
        guard manage else { return }
        let trimmed = name.trimmedField
        let org = env.session.currentOrgID
        action.run({
            let created = try await env.api.change(.post, "forms", ["name": .string(trimmed.isEmpty ? "Untitled form" : String(trimmed.prefix(FormLimits.maxName)))])
            if !created.record.recordID.isEmpty, env.session.currentOrgID == org { openedTab = .build; opened = created.record.recordID }
        }, in: org)
    }

    private func duplicate(_ form: WorkspaceDocument) {
        guard manage, !action.busy, let job = FormCopies.shared.begin(form, session: env.session) else { return }
        finishCopy(job)
    }

    /// Runs or resumes one copy; a fresh-sign-in retry continues the same copy under the same sign-in.
    private func finishCopy(_ job: UUID) {
        guard manage, !action.busy, let scope = FormCopyScope(env.session),
              let held = FormCopies.shared.job(job), held.scope == scope, !held.running else { return }
        let api = env.api
        let session = env.session
        action.run({
            let id = try await FormCopies.shared.finish(job, api: api) { FormCopyScope(session) }
            if FormCopyScope(session) == scope { openedTab = .build; opened = id }
        }, in: scope.owner.orgID)
    }

    /// The member confirmed a new copy: the list is read again first, then a fresh key and start time are used once.
    private func startOverCopy(_ job: UUID) {
        guard manage, !action.busy, let scope = FormCopyScope(env.session),
              let held = FormCopies.shared.job(job), held.scope == scope, !held.running else { return }
        let api = env.api
        let session = env.session
        let attempt = UUID()
        action.run({
            try await FormCopies.shared.startOver(job, attempt: attempt, api: api) { FormCopyScope(session) }
            let id = try await FormCopies.shared.finish(job, api: api) { FormCopyScope(session) }
            if FormCopyScope(session) == scope { openedTab = .build; opened = id }
        }, in: scope.owner.orgID)
    }
}

enum FormTab: String, CaseIterable, Identifiable {
    case build, design, settings, share, analytics, submissions
    var id: String { rawValue }
    var label: String { rawValue.workspaceLabel }
    var symbol: String {
        switch self {
        case .build: "hammer"
        case .design: "paintpalette"
        case .settings: "gearshape"
        case .share: "square.and.arrow.up"
        case .analytics: "chart.bar"
        case .submissions: "tray.full"
        }
    }
}

/// One form by id: the stable entry for native pushes from anywhere in the app.
struct FormDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    let formID: String
    @State private var store: FormEditorStore
    @State private var tab: FormTab
    @State private var showInspector = false
    @State private var inserting: Slot?
    @State private var outline = false
    @State private var previewing = false
    @State private var action = WorkspaceAction()
    @State private var ask: Ask?
    @State private var frozen: Frozen?
    @State private var duplicated: String?

    private struct Slot: Identifiable { let index: Int; var id: Int { index } }

    /// A status change or deletion as asked: the form, its state and the member's access at that moment.
    private struct Frozen {
        let asked: WorkspaceAsk<Void>
        let formID: String
        let form: WorkspaceDocument
    }

    private enum Ask: Identifiable {
        case save, publish([String]), unpublish, archive, restore, delete, leave, discard, restoreDraft
        var id: String { String(describing: self) }
    }

    init(formID: String, tab: FormTab = .build) {
        self.formID = formID
        _store = State(initialValue: FormEditorStore(formID: formID))
        _tab = State(initialValue: tab)
    }

    /// Edits only on a copy verified for this member, workspace, access and sign-in now.
    private var canEdit: Bool { env.session.canAct(.manageContacts) && store.isCurrent(env.session) }
    private var compact: Bool { sizeClass == .compact }
    /// The same member's form, kept while they look at another workspace.
    private var wrongWorkspace: Bool {
        store.loaded && store.scope?.owner.userID == env.session.user?.id && store.loadedOrg != env.session.currentOrgID
    }
    /// What the session's access, server and sign-in now read under; a change rereads.
    private var readKey: String {
        [env.session.shellIdentity, APIClient.originKey(), String(env.session.clientPreviewSignIn)].joined(separator: "|")
    }

    var body: some View {
        Group {
            if !env.session.can(.viewContacts) {
                ContentUnavailableView("No access to forms", systemImage: "lock",
                                       description: Text("Ask an admin for the View contacts permission."))
            } else if wrongWorkspace {
                ContentUnavailableView {
                    Label("Different workspace", systemImage: "arrow.left.arrow.right")
                } description: {
                    Text("This form belongs to the workspace you switched away from. Unsaved changes already kept on this device stay there for when you return.")
                } actions: { Button("Back to forms") { dismiss() } }
            } else if store.loaded && !store.shows(env.session) {
                // Read for another member, server or sign-in: nothing of it shows while it is read again.
                ProgressView()
            } else if let issue = store.loadIssue {
                switch issue {
                case .missing:
                    ContentUnavailableView("Form not found", systemImage: "questionmark.folder",
                                           description: Text("It may have been deleted by a teammate."))
                case .forbidden(let message):
                    ContentUnavailableView("No access", systemImage: "lock", description: Text(message))
                case .failed(let message):
                    ContentUnavailableView {
                        Label("Couldn't open the form", systemImage: "exclamationmark.triangle")
                    } description: { Text(message) } actions: {
                        Button("Try again") { Task { await reload() } }
                    }
                }
            } else if !store.loaded {
                ProgressView()
            } else {
                editor
            }
        }
        .navigationTitle(store.shows(env.session) && !wrongWorkspace ? store.draft.text("name", "Form") : "Form")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(store.dirty && canEdit)
        .task(id: readKey) {
            // A new member, workspace or access reads it again; returning to the form's workspace resumes the device copy.
            if !store.loaded || !wrongWorkspace { await reload() }
        }
        .presenceResource(store.isCurrent(env.session) ? "form:\(formID)" : nil, action: canEdit ? "editing" : "viewing")
        .onChange(of: env.session.workspaceOwner) { old, new in
            // Signed out or switched: pending device writes for this form stop here.
            if old != new { store.abandon(next: new) }
        }
        .onChange(of: canEdit) { if !canEdit { store.recovery = nil } }
        .onChange(of: readKey) {
            // A prompt belongs to the access and sign-in it was asked under.
            ask = nil
            frozen = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .formsDomainDidChange)) { note in
            // The share address and every link built on it moved: hide them and read the form again, keeping edits.
            guard store.loaded, let org = note.object as? String, org == store.loadedOrg else { return }
            store.linksStale = true
            Task { await reload() }
        }
        .navigationDestination(item: $duplicated) { FormDetailView(formID: $0) }
        .workspaceAction(action)
    }

    private func reload() async {
        await store.load(env.api, session: env.session)
    }

    // MARK: Editor

    @ViewBuilder private var editor: some View {
        VStack(spacing: 0) {
            banners
            tabStrip
            Divider()
            content
        }
        .toolbar { toolbar }
        .sheet(item: $inserting) { slot in
            NavigationStack {
                FormPaletteView(atLimit: store.fields.count >= FormLimits.maxFields) { kind in
                    store.insert(kind, at: slot.index)
                    inserting = nil
                    UIAccessibility.post(notification: .announcement, argument: "\(kind.label) added")
                }
                .navigationTitle("Add block")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { inserting = nil } } }
            }
            .presentationDetents([.medium, .large])
        }
        .fullScreenCover(isPresented: $previewing) {
            HostedFormPreview(draft: store.draft, assets: FormAssets(store.server),
                              captcha: store.draft.flag("captcha_enabled") && store.config.flag("captcha_available"),
                              redirectActive: store.draft.text("redirect_url") == store.server.text("redirect_url")
                                  ? store.server["redirect_url_active"].map { $0 != .bool(false) } : nil)
        }
        .confirmationDialog(askTitle, isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }),
                            titleVisibility: .visible, presenting: ask) { ask in
            askButtons(ask)
        } message: { ask in
            Text(askMessage(ask))
        }
        .confirmationDialog("A teammate changed the \(store.conflict?.summary ?? "form") while you were editing",
                            isPresented: Binding(get: { store.conflict != nil }, set: { if !$0 { store.conflict = nil } }),
                            titleVisibility: .visible, presenting: store.conflict) { conflict in
            Button("Keep mine and save") { run { _ = try await store.save(env.api, overwrite: true) } }
            Button("Use their version") { store.acceptTheirs(conflict) }
            Button("Keep editing", role: .cancel) { store.conflict = nil }
        } message: { _ in
            Text("Saving keeps your version of these parts and merges their other edits. Using theirs replaces only your edits to these parts.")
        }
        .onChange(of: tab) {
            if tab != .build { showInspector = false } else if !compact && store.selection != nil { showInspector = true }
        }
        .onChange(of: store.selection) {
            if !compact && tab == .build && store.selection != nil { showInspector = true }
        }
    }

    @ViewBuilder private var banners: some View {
        if let notice = store.notice {
            HStack(alignment: .firstTextBaseline) {
                Label(notice, systemImage: "exclamationmark.triangle").font(.footnote)
                Spacer()
                Button("Reload") { Task { await reload() } }.font(.footnote.weight(.semibold))
                Button("Dismiss") { store.notice = nil }.font(.footnote)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(WTheme.fill)
        }
        if let recovery = store.recovery, canEdit {
            HStack(alignment: .firstTextBaseline) {
                Label("Unsaved changes from \(recovery.savedAt.formatted(.relative(presentation: .named))) are on this device.",
                      systemImage: "clock.arrow.circlepath")
                    .font(.footnote)
                Spacer()
                Button("Restore") { ask = .restoreDraft }.font(.footnote.weight(.semibold))
                Button("Dismiss") { store.dropRecovery() }.font(.footnote)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(WTheme.accentSoft)
        }
        if env.session.canAct(.manageContacts) && !canEdit && !wrongWorkspace {
            HStack(alignment: .firstTextBaseline) {
                Label("Your access changed since this copy was read. Reload the form to edit it; your edits are kept.",
                      systemImage: "arrow.clockwise")
                    .font(.footnote)
                Spacer()
                Button("Reload") { Task { await reload() } }.font(.footnote.weight(.semibold))
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(WTheme.fill)
        } else if !canEdit && env.session.can(.viewContacts) && !wrongWorkspace {
            Label("View only. Editing forms needs the Manage contacts permission.", systemImage: "eye")
                .font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(WTheme.fill)
        }
    }

    private var tabStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(FormTab.allCases) { item in
                        Button { withAnimation(.snappy) { tab = item } } label: {
                            Label(item.label, systemImage: item.symbol)
                                .font(.subheadline.weight(tab == item ? .semibold : .regular))
                                .foregroundStyle(tab == item ? WTheme.ink : WTheme.inkSecondary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 44)
                                .overlay(alignment: .bottom) {
                                    if tab == item { Capsule().fill(WTheme.accent).frame(height: 2) }
                                }
                        }
                        .buttonStyle(.plain)
                        .id(item)
                        .accessibilityAddTraits(tab == item ? [.isSelected, .isButton] : .isButton)
                    }
                    StatusPill(text: store.status.workspaceLabel, tone: FormsView.tone(store.status)).padding(.leading, 8)
                    ResourceViewers(resource: "form:\(formID)").padding(.leading, 4)
                }
                .padding(.horizontal, 12)
            }
            .onChange(of: tab) { withAnimation { proxy.scrollTo(tab, anchor: .center) } }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Form sections")
    }

    @ViewBuilder private var content: some View {
        switch tab {
        case .build: build
        case .design: design
        case .settings: FormSettingsPanel(store: store, canEdit: canEdit)
        case .share: FormShareView(store: store, canEdit: canEdit)
        case .analytics: FormAnalyticsView(store: store)
        case .submissions: FormSubmissionsView(store: store)
        }
    }

    private var canvas: some View {
        FormBuildCanvas(store: store, canEdit: canEdit && tab == .build, compact: compact || !wideCanvas,
                        inspect: inspect, insert: { inserting = Slot(index: $0) })
    }

    private var wideCanvas: Bool { !compact && tab == .build && !showInspector }

    @ViewBuilder private var build: some View {
        HStack(spacing: 0) {
            if !compact && canEdit && !outline {
                FormPaletteView(atLimit: store.fields.count >= FormLimits.maxFields, draggable: true) { kind in
                    let index = store.selection.flatMap { id in store.fields.firstIndex { $0.recordID == id } }.map { $0 + 1 }
                    store.insert(kind, at: index)
                }
                .frame(width: 230)
                Divider()
            }
            if outline {
                FormOutlineList(store: store, canEdit: canEdit, inspect: inspect, insert: { inserting = Slot(index: $0) })
            } else {
                canvas
            }
        }
        .inspector(isPresented: $showInspector) {
            NavigationStack {
                if let id = store.selection {
                    FormFieldInspector(store: store, fieldID: id, close: compact ? { showInspector = false } : nil)
                        .id(id)
                } else {
                    ContentUnavailableView("Select a block", systemImage: "hand.tap",
                                           description: Text("Tap a field on the canvas to edit its label, options and contact mapping."))
                }
            }
            .inspectorColumnWidth(min: 300, ideal: 360, max: 460)
            .presentationDetents([.medium, .large])
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        .safeAreaInset(edge: .bottom) {
            if compact && canEdit && !outline {
                HStack {
                    Button("Add block", systemImage: "plus") {
                        let index = store.selection.flatMap { id in store.fields.firstIndex { $0.recordID == id } }.map { $0 + 1 }
                        inserting = Slot(index: index ?? store.fields.count)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.fields.count >= FormLimits.maxFields)
                    if let id = store.selection {
                        Button("Edit", systemImage: "slider.horizontal.3") { inspect(id) }.buttonStyle(.bordered)
                    }
                }
                .padding(8)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 6)
            }
        }
    }

    @ViewBuilder private var design: some View {
        if compact {
            VStack(spacing: 0) {
                FormBuildCanvas(store: store, canEdit: false, compact: true, inspect: { _ in }, insert: { _ in })
                    .frame(maxHeight: .infinity)
                Divider()
                FormDesignPanel(store: store, canEdit: canEdit).frame(maxHeight: .infinity)
            }
        } else {
            HStack(spacing: 0) {
                FormBuildCanvas(store: store, canEdit: false, compact: false, inspect: { _ in }, insert: { _ in })
                Divider()
                FormDesignPanel(store: store, canEdit: canEdit).frame(width: 400)
            }
        }
    }

    private func inspect(_ id: String) {
        store.selection = id
        showInspector = true
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if store.dirty && canEdit {
            ToolbarItem(placement: .topBarLeading) {
                Button("Back", systemImage: "chevron.left") { ask = .leave }
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if canEdit && [.build, .design, .settings].contains(tab) {
                Button("Undo", systemImage: "arrow.uturn.backward") { store.undo() }
                    .disabled(!store.canUndo).keyboardShortcut("z", modifiers: .command)
                Button("Redo", systemImage: "arrow.uturn.forward") { store.redo() }
                    .disabled(!store.canRedo).keyboardShortcut("z", modifiers: [.command, .shift])
            }
            if canEdit {
                Button("Save") { requestSave() }
                    .disabled(!store.dirty || action.busy)
                    .keyboardShortcut("s", modifiers: .command)
            }
            Menu {
                Button("Preview", systemImage: "eye") { previewing = true }
                if tab == .build {
                    Toggle(isOn: $outline) { Label("List view", systemImage: "list.bullet") }
                }
                if canEdit {
                    Divider()
                    statusActions
                    if store.dirty {
                        Button("Discard changes", systemImage: "arrow.uturn.backward.circle", role: .destructive) { ask = .discard }
                    }
                    Button(store.dirty ? "Duplicate saved version" : "Duplicate form", systemImage: "plus.square.on.square") {
                        duplicateSaved()
                    }
                    Button("Delete form", systemImage: "trash", role: .destructive) { prompt(.delete) }
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
        }
    }

    @ViewBuilder private var statusActions: some View {
        switch store.status {
        case "published":
            Button("Unpublish", systemImage: "pause.circle") { prompt(.unpublish) }
            Button("Archive", systemImage: "archivebox") { prompt(.archive) }
        case "archived":
            Button("Restore as draft", systemImage: "tray.and.arrow.up") { prompt(.restore) }
            Button("Publish", systemImage: "paperplane") { requestPublish() }
        default:
            Button("Publish", systemImage: "paperplane") { requestPublish() }
            Button("Archive", systemImage: "archivebox") { prompt(.archive) }
        }
    }

    private var campaignChanged: Bool { store.draft.text("campaign_id") != store.baseline.text("campaign_id") && !store.draft.text("campaign_id").isEmpty }

    private func requestSave() {
        if let issue = store.issues.first {
            if let id = issue.fieldID { store.selection = id; tab = .build; inspect(id) }
            action.error = issue.message
            return
        }
        if store.isPublished || campaignChanged { ask = .save } else { run { _ = try await store.save(env.api) } }
    }

    private func requestPublish() {
        let problems = FormValidation.publishProblems(store.fields)
        if let blocking = problems.blocking {
            tab = .build
            action.error = blocking
            return
        }
        if let issue = store.issues.first {
            action.error = issue.message
            return
        }
        prompt(.publish(problems.warnings))
    }

    /// Asks about a status change or deletion, freezing what the member sees now.
    private func prompt(_ next: Ask) {
        guard canEdit, !action.busy else { return }
        frozen = Frozen(asked: WorkspaceAsk((), message: "", session: env.session), formID: formID, form: store.server)
        ask = next
    }

    /// Runs a confirmed status change or deletion only while the prompt still describes the form and the member.
    private func confirmed(_ operation: @escaping @MainActor () async throws -> Void) {
        let held = frozen
        frozen = nil
        guard let held, held.formID == store.formID, canEdit, !action.busy, held.asked.current(env.session) else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        if FormSnapshot.materiallyChanged(held.form, store.server) {
            action.error = Self.drifted(store.server)
            return
        }
        let session = env.session
        let api = env.api
        let path = store.path
        action.run({
            // Checked again on a fresh-sign-in retry, which reruns this under the same sign-in.
            guard held.asked.current(session), session.canAct(.manageContacts) else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
            let now: WorkspaceDocument = try await api.get(path)
            if FormSnapshot.materiallyChanged(held.form, now) {
                await reload()
                throw WorkspaceIssue(Self.drifted(now))
            }
            try await operation()
        }, in: held.asked.org)
    }

    private static func drifted(_ now: WorkspaceDocument) -> String {
        let status = now.text("status", "draft")
        let count = now.int("submissions_count")
        return "This form changed since you were asked: it's \(status == "draft" ? "a draft" : status.workspaceLabel.lowercased()) with \(FormListMetrics.count(count, "submission", "submissions")) now. Nothing was done; check it and choose again. Your unsaved edits are kept."
    }

    private var askTitle: String {
        switch ask {
        case .save: store.isPublished ? "Apply these changes to the live form?" : "Save these changes?"
        case .publish: "Publish this form?"
        case .unpublish: "Unpublish this form?"
        case .archive: "Archive this form?"
        case .restore: "Restore as a draft?"
        case .delete: "Delete \(store.draft.text("name", "this form"))?"
        case .leave: "Leave with unsaved changes?"
        case .discard: "Discard your changes?"
        case .restoreDraft: "Restore the changes kept on this device?"
        case nil: ""
        }
    }

    private func askMessage(_ ask: Ask) -> String {
        let enroll = campaignChanged ? " New submissions will join the selected campaign as leads and get its emails on its schedule, and the campaign keeps running for new leads." : ""
        switch ask {
        case .save: return (store.isPublished ? "Visitors see the new version right away." : "") + enroll
        case .publish(let warnings):
            return (["Anyone with the link or an embed can submit it\(store.dirty ? ", including your unsaved edits" : "")."] + warnings)
                .joined(separator: " ") + enroll
        case .unpublish: return "The link and embeds stop accepting responses. Submissions are kept."
        case .archive: return "The page goes offline and the form moves to Archived. Submissions are kept."
        case .restore: return "It stays offline until you publish it again."
        case .delete:
            let form = frozen?.form ?? store.server
            let count = form.int("submissions_count")
            let live = form.text("status") == "published" ? " It is live now; its link stops working." : ""
            return "The form and its \(FormListMetrics.count(count, "submission", "submissions")) are deleted for good. Contacts it created are kept." + live
        case .leave: return "Your edits stay on this device and you can restore them when you reopen the form."
        case .discard: return "The draft goes back to the last saved version. Undo can bring it back while you stay here."
        case .restoreDraft:
            return "The parts you changed on this device replace what the editor shows. Parts a teammate saved since are kept, and Undo brings the current version back."
        }
    }

    @ViewBuilder private func askButtons(_ ask: Ask) -> some View {
        switch ask {
        case .save: Button("Save") { run { _ = try await store.save(env.api) } }
        case .publish: Button("Publish") { confirmed { _ = try await store.save(env.api, status: "published") } }
        case .unpublish: Button("Unpublish", role: .destructive) { confirmed { try await store.changeStatus(env.api, to: "draft") } }
        case .archive: Button("Archive", role: .destructive) { confirmed { try await store.changeStatus(env.api, to: "archived") } }
        case .restore: Button("Restore") { confirmed { try await store.changeStatus(env.api, to: "draft") } }
        case .delete:
            Button("Delete form", role: .destructive) {
                confirmed {
                    try await env.api.change(.delete, store.path)
                    store.dropRecovery()
                    dismiss()
                }
            }
        case .leave:
            Button("Save and leave") {
                run {
                    if try await store.save(env.api) != .conflicted, !store.dirty { dismiss() }
                }
            }
            Button("Leave without saving", role: .destructive) { dismiss() }
        case .discard: Button("Discard", role: .destructive) { store.discard() }
        case .restoreDraft: Button("Restore") { store.restoreRecovery() }
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        action.run(operation, in: env.session.currentOrgID)
    }

    /// Copies the saved version as a draft; a fresh-sign-in retry resumes the same copy, and an unfinished one is listed under Forms.
    private func duplicateSaved() {
        guard canEdit, !action.busy, let scope = FormCopyScope(env.session), store.loadedOrg == scope.owner.orgID,
              let job = FormCopies.shared.begin(store.server, session: env.session) else { return }
        let api = env.api
        let session = env.session
        action.run({
            let id = try await FormCopies.shared.finish(job, api: api) { FormCopyScope(session) }
            if FormCopyScope(session) == scope { duplicated = id }
        }, in: scope.owner.orgID)
    }
}

/// A list row's title, state, numbers and labels.
private struct FormRowText: View {
    let title: String
    let state: String
    let tone: Tone
    let metrics: FormListMetrics
    let chips: [String]
    let large: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            heading
            Text(metrics.shownNumbers.joined(separator: " · "))
                .font(.subheadline).monospacedDigit().foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(metrics.lastSubmissionText).font(.caption).foregroundStyle(WTheme.inkSecondary)
            if !chips.isEmpty {
                Label(chipText, systemImage: "tag")
                    .font(.caption).foregroundStyle(WTheme.inkSecondary).lineLimit(large ? 3 : 1)
            }
        }
    }

    @ViewBuilder private var heading: some View {
        if large {
            Text(title).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
            StatusPill(text: state, tone: tone)
        } else {
            HStack(spacing: 6) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(2)
                StatusPill(text: state, tone: tone)
            }
        }
    }

    private var chipText: String {
        let shown: String = chips.prefix(2).joined(separator: ", ")
        return chips.count > 2 ? "\(shown) +\(chips.count - 2)" : shown
    }
}

/// The row's daily submissions over the list's trend window; the row's label already speaks it.
private struct FormSparkline: View {
    let trend: [Int]

    private struct Point: Identifiable {
        let day: Int
        let count: Int
        var id: Int { day }
    }

    var body: some View {
        let points: [Point] = trend.enumerated().map { Point(day: $0.offset, count: $0.element) }
        let top: Int = max(1, trend.max() ?? 1)
        Chart(points) { point in
            AreaMark(x: .value("Day", point.day), y: .value("Submissions", point.count))
                .foregroundStyle(WTheme.positive.opacity(0.25))
            LineMark(x: .value("Day", point.day), y: .value("Submissions", point.count))
                .foregroundStyle(WTheme.positive)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: 0...top)
        .frame(width: 64, height: 28)
        .accessibilityHidden(true)
    }
}

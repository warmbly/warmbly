import Charts
import Combine
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Opens a linked contact or campaign through the app's by-id destination, which checks access and restricted scope and keeps the back control.
struct FormLinkedRecord: View {
    enum Kind { case contact, campaign }
    let kind: Kind
    let id: String

    /// The route for a well-formed id; nil when the server sent no UUID.
    static func route(_ kind: Kind, _ raw: String) -> AppRoute? {
        guard let id = AppLinkParser.uuid(raw) else { return nil }
        switch kind {
        case .contact: return .contact(id: id)
        case .campaign: return .campaign(id: id)
        }
    }

    var body: some View {
        if let route = Self.route(kind, id) {
            AppLinkDestination(route: route)
        } else {
            AppLinkUnavailable(title: kind == .contact ? "Contact unavailable" : "Campaign unavailable",
                               message: "This link doesn't name a record the app can open.")
        }
    }
}

// MARK: - Analytics

struct FormAnalyticsView: View {
    @Environment(AppEnvironment.self) private var env
    let store: FormEditorStore
    @State private var range = "30d"

    var body: some View {
        WorkspaceScreen("Analytics", .init("\(store.path)/stats", query: ["range": range]), record: Self.statsRecord) {
            Picker("Period", selection: $range) {
                Text("7 days").tag("7d")
                Text("30 days").tag("30d")
                Text("90 days").tag("90d")
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
        } content: { page, _ in
            let stats = page.root
            let totals = stats.object("totals")
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 12)], spacing: 12) {
                    stat("Views", text: Self.count(totals["views"]))
                    stat("Starts", text: Self.count(totals["starts"]))
                    stat("Submissions", text: Self.count(totals["submissions"]))
                    stat("Completion", text: Self.percent(totals["completion_rate"]))
                    stat("Identified", text: Self.count(totals["identified_visitors"]))
                }
                .padding(.vertical, 4)
            }
            let daily = stats.rows("daily")
            if !daily.isEmpty {
                Section("Daily") {
                    Chart {
                        ForEach(Array(daily.enumerated()), id: \.offset) { _, day in
                            ForEach([("Views", "views"), ("Starts", "starts"), ("Submissions", "submissions")], id: \.1) { name, key in
                                LineMark(x: .value("Day", Self.day(day.text("date"))), y: .value(name, day.int(key)))
                                    .foregroundStyle(by: .value("Series", name))
                                    .interpolationMethod(.monotone)
                            }
                        }
                    }
                    .chartForegroundStyleScale(["Views": WTheme.info, "Starts": WTheme.special, "Submissions": WTheme.positive])
                    .frame(height: 200)
                    .accessibilityLabel("Daily views, starts and submissions")
                }
            }
            let pages = stats.rows("pages")
            if pages.count > 1 {
                Section {
                    let top = max(pages.map { $0.int("reached") }.max() ?? 1, 1)
                    ForEach(Array(pages.enumerated()), id: \.offset) { _, step in
                        let reached = step.int("reached")
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(step.text("title", "Page \(step.int("page_index") + 1)"))
                                Spacer()
                                Text("\(reached.formatted()) reached").monospacedDigit().foregroundStyle(.secondary)
                            }
                            ProgressView(value: Double(reached), total: Double(top)).tint(WTheme.accent)
                            Text("\(Self.share(step.int("completed_from"), of: reached)) of them submitted")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Drop-off by page")
                }
            }
            breakdown("Sources", stats.rows("sources"))
            breakdown("Campaigns", stats.rows("campaigns"))
            breakdown("Countries", stats.rows("countries"))
            breakdown("Devices", stats.rows("devices"))
            let identified = stats.rows("identified")
            Section {
                if identified.isEmpty {
                    Text("No identified visitors yet. Send personalized links from a campaign to see who opened the form.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(identified.enumerated()), id: \.offset) { _, visitor in
                    let row = WorkspaceRow(visitor.firstText(["name", "email"], fallback: "Contact"),
                                           [visitor.text("email"), visitor.text("campaign")].filter { !$0.isEmpty }.joined(separator: " · "),
                                           symbol: visitor.flag("completed") ? "checkmark.circle.fill" : "hourglass",
                                           color: visitor.flag("completed") ? WTheme.positive : WTheme.warning,
                                           value: visitor.flag("completed") ? "Submitted" : "Page \(visitor.int("furthest_page") + 1)")
                    if let route = FormLinkedRecord.route(.contact, visitor.text("contact_id")), route.allowed(env) {
                        NavigationLink { AppLinkDestination(route: route) } label: { row }
                    } else {
                        row
                    }
                }
            } header: {
                Text("Identified visitors")
            }
        }
    }

    /// A current read of this range: numeric totals, and each list an array of objects, null or absent.
    static var statsRecord: WorkspaceRecord {
        WorkspaceRecord("analytics", presence: nil) { page in validStats(page.root) }
    }

    nonisolated static func validStats(_ stats: WorkspaceDocument) -> Bool {
        guard case .object(let totals)? = stats["totals"],
              ["views", "starts", "submissions", "completion_rate"].allSatisfy({ isNumber(totals[$0]) }),
              totals["identified_visitors"].map({ $0 == .null || isNumber($0) }) ?? true else { return false }
        return ["daily", "pages", "sources", "countries", "devices", "campaigns", "identified"].allSatisfy { key in
            switch stats[key] {
            case nil, .null?: true
            case .array(let items)?: items.allSatisfy { if case .object = $0 { true } else { false } }
            default: false
            }
        }
    }

    nonisolated static func isNumber(_ value: WorkspaceValue?) -> Bool {
        if case .number? = value { true } else { false }
    }

    /// A count the server sent, or a dash when an older server leaves it out.
    static func count(_ value: WorkspaceValue?) -> String {
        guard case .number(let n) = value else { return "–" }
        return NSDecimalNumber(decimal: n).intValue.formatted()
    }

    static func percent(_ value: WorkspaceValue?) -> String {
        guard case .number(let rate) = value else { return "–" }
        return (NSDecimalNumber(decimal: rate).doubleValue).formatted(.percent.precision(.fractionLength(0...1)))
    }

    static func share(_ part: Int, of whole: Int) -> String {
        guard whole > 0 else { return "0%" }
        return (Double(part) / Double(whole)).formatted(.percent.precision(.fractionLength(0)))
    }

    static func day(_ raw: String) -> Date {
        (try? Date.ISO8601FormatStyle().year().month().day().parse(String(raw.prefix(10)))) ?? .distantPast
    }

    private func stat(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased()).font(.caption2.weight(.medium)).tracking(1.2).foregroundStyle(.secondary)
            Text(text).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func breakdown(_ title: String, _ rows: [WorkspaceDocument]) -> some View {
        if !rows.isEmpty {
            Section(title) {
                let top = max(rows.map { $0.int("count") }.max() ?? 1, 1)
                ForEach(Array(rows.prefix(8).enumerated()), id: \.offset) { _, row in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(row.text("key", "Unknown")).lineLimit(2)
                            Spacer()
                            Text(row.int("count").formatted()).monospacedDigit().foregroundStyle(.secondary)
                        }
                        ProgressView(value: Double(row.int("count")), total: Double(top)).tint(WTheme.accent)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

// MARK: - Submissions

/// Why the submissions list could not be read to its end; only reading again from the start can finish it.
enum FormPagingIssue: LocalizedError {
    case repeated, noMarker, malformed

    var errorDescription: String? {
        switch self {
        case .repeated: "The server sent a page of submissions it had already sent, so the list couldn't be read to the end. Reload to start again."
        case .noMarker: "The server said there were more submissions but not where they start, so the list couldn't be read to the end. Reload to start again."
        case .malformed: "The server sent submissions for another form or workspace, or in a shape that couldn't be read, so they weren't shown. Reload to start again."
        }
    }
}

extension FormEditorStore {
    /// The verified scope of the form on screen while it still matches the session; nil otherwise.
    func verified(_ session: SessionStore) -> FormReadScope? { isCurrent(session) ? scope : nil }
}

/// Pages submissions by cursor, or raw `created_at` when none is issued; reads are bound to their `Scope`, and a late answer after a change is dropped.
@MainActor @Observable
final class FormSubmissionsLoader {
    enum Next: Equatable { case cursor(String), before(String) }

    /// The form and its verified read scope (member, workspace, sign-in, server and access).
    struct Scope: Equatable {
        let path: String
        let formID: String
        let read: FormReadScope
        var owner: WorkspaceOwner { read.owner }

        @MainActor init?(_ store: FormEditorStore, _ session: SessionStore) {
            guard let read = store.verified(session) else { return nil }
            path = store.path
            formID = store.formID
            self.read = read
        }

        /// Whether the form on screen is still verified for exactly this scope.
        @MainActor func current(_ store: FormEditorStore, _ session: SessionStore) -> Bool {
            Scope(store, session) == self && !Task.isCancelled
        }
    }

    private(set) var rows: [WorkspaceDocument] = []
    /// Identified visitors from `/stats`, read for the same scope as the rows.
    private(set) var visitors: [WorkspaceDocument] = []
    private(set) var next: Next?
    private(set) var loading = false
    private(set) var issue: String?
    private(set) var loaded = false
    /// A further page failed; the rows shown are still current and that page can be asked again.
    private(set) var failedMore = false
    /// The server's paging repeated itself or ended without a way on; only a reload from the start can finish it.
    private(set) var broken = false
    /// What the rows on screen were read for; nil while nothing is.
    private(set) var scope: Scope?
    /// Pages loaded past the first, so a refresh reads back as many.
    private(set) var extraPages = 0
    private var followed: Set<String> = []
    /// Deleted here; an answer read before the delete never brings them back.
    private var removedIDs: Set<String> = []
    private var generation = 0
    private var statsGeneration = 0

    /// Every submission is on screen: the last page said there were no more.
    var complete: Bool { loaded && next == nil && !broken }

    /// Reads the first page, and as many further pages as were shown for the same scope, then swaps them in at once.
    func reload(_ api: APIClient, store: FormEditorStore, session: SessionStore) async {
        generation += 1
        let request = generation
        // Only a form verified for the session now is read; anything held for another is dropped first.
        guard let here = Scope(store, session) else {
            clear()
            issue = nil
            return
        }
        if scope != nil, scope != here { clear() }
        loading = true
        defer { if request == generation { loading = false } }
        let identity = await api.identity
        guard request == generation, here.current(store, session) else { return }
        guard identity == here.read.identity else {
            clear()
            return
        }
        let depth = scope == nil ? 0 : extraPages
        do {
            var known = Set<String>()
            var seen = Set<String>()
            var out: [WorkspaceDocument] = []
            var marker: Next?
            var fetched = 0
            repeat {
                try Task.checkCancellation()
                guard request == generation, here.current(store, session) else { return }
                let after = marker
                let page = try await Self.bound(here) { try await Self.fetch(api, path: here.path, org: here.owner.orgID, after: after) }
                marker = try Self.step(page, known: &known, followed: &seen, into: &out)
                fetched += 1
            } while marker != nil && fetched <= depth
            try Task.checkCancellation()
            guard request == generation, here.current(store, session) else { return }
            rows = out.filter { !removedIDs.contains($0.recordID) }
            next = marker
            followed = seen
            extraPages = fetched - 1
            scope = here
            loaded = true
            issue = nil
            failedMore = false
            broken = false
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            fail(error, more: false)
        }
    }

    /// The next page for the rows on screen; after a failure, the same page again.
    func more(_ api: APIClient, store: FormEditorStore, session: SessionStore) async {
        guard !loading, let after = next, let here = scope, here.current(store, session) else { return }
        generation += 1
        let request = generation
        loading = true
        defer { if request == generation { loading = false } }
        let identity = await api.identity
        guard request == generation, self.scope == here, here.current(store, session), identity == here.read.identity else { return }
        do {
            let page = try await Self.bound(here) { try await Self.fetch(api, path: here.path, org: here.owner.orgID, after: after) }
            try Task.checkCancellation()
            guard request == generation, self.scope == here, here.current(store, session) else { return }
            var known = Set(rows.map(\.recordID))
            var seen = followed
            var out: [WorkspaceDocument] = []
            let marker = try Self.step(page, known: &known, followed: &seen, into: &out)
            rows += out.filter { !removedIDs.contains($0.recordID) }
            next = marker
            followed = seen
            extraPages += 1
            issue = nil
            failedMore = false
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            fail(error, more: true)
        }
    }

    /// The identified visitors, kept only while they belong to the rows' scope.
    func loadVisitors(_ api: APIClient, store: FormEditorStore, session: SessionStore) async {
        statsGeneration += 1
        let request = statsGeneration
        guard let here = scope, here.current(store, session) else { return }
        let identity = await api.identity
        guard request == statsGeneration, identity == here.read.identity, scope == here, here.current(store, session) else { return }
        do {
            let stats: WorkspaceDocument = try await Self.bound(here) { try await api.get("\(here.path)/stats", query: ["range": "90d"]) }
            guard request == statsGeneration, scope == here, here.current(store, session) else { return }
            // An unreadable list keeps the visitors already shown rather than being taken as none.
            guard let read = Self.visitors(stats) else { return }
            visitors = read
        } catch {
            guard request == statsGeneration, scope == here, !Task.isCancelled else { return }
            if Self.classify(error) == .revoked { visitors = [] }
        }
    }

    /// Identified visitors with a well-formed contact id; nil when the list is not one.
    nonisolated static func visitors(_ stats: WorkspaceDocument) -> [WorkspaceDocument]? {
        switch stats["identified"] {
        case nil, .null?: return []
        case .array(let items)?:
            var out: [WorkspaceDocument] = []
            for item in items {
                guard case .object(let visitor) = item, isUUID(visitor["contact_id"]) else { return nil }
                out.append(visitor)
            }
            return out
        default: return nil
        }
    }

    /// Rows deleted under `scope`; ignored when the rows on screen were read for another.
    func removed(_ ids: Set<String>, scope deletedIn: Scope) {
        guard scope == deletedIn, !ids.isEmpty else { return }
        removedIDs.formUnion(ids)
        rows.removeAll { ids.contains($0.recordID) }
    }

    private enum Failure { case transient, revoked, paging, silent }

    private static func classify(_ error: Error) -> Failure {
        switch error {
        case is CancellationError: return .silent
        case is FormPagingIssue: return .paging
        case is RequestScopeError: return .revoked
        case let failure as APIError:
            switch failure {
            case .network, .rateLimited, .decoding: return .transient
            case .server(let status, _): return status >= 500 || status == 408 ? .transient : .revoked
            case .unauthorized, .notConfigured: return .revoked
            }
        case is URLError, is WorkspaceIssue: return .transient
        default: return .revoked
        }
    }

    private func fail(_ error: Error, more: Bool) {
        switch Self.classify(error) {
        case .silent:
            return
        case .transient:
            failedMore = more && loaded
        case .paging:
            broken = true
            failedMore = false
            next = nil
        case .revoked:
            clear()
        }
        issue = error.localizedDescription
    }

    private func clear() {
        rows = []
        visitors = []
        next = nil
        loaded = false
        scope = nil
        extraPages = 0
        followed = []
        removedIDs = []
        failedMore = false
        broken = false
        statsGeneration += 1
    }

    /// Adds a page's new rows; a marker or a page already seen means the list is going in a circle.
    private static func step(_ page: ([WorkspaceDocument], Next?), known: inout Set<String>, followed: inout Set<String>,
                             into out: inout [WorkspaceDocument]) throws -> Next? {
        let fresh = page.0.filter { $0.recordID.isEmpty || known.insert($0.recordID).inserted }
        out += fresh
        guard let next = page.1 else { return nil }
        guard followed.insert(next.key).inserted, page.0.isEmpty || !fresh.isEmpty else { throw FormPagingIssue.repeated }
        return next
    }

    private static func bound<T>(_ scope: Scope, _ read: () async throws -> T) async throws -> T {
        try await WorkspaceContext.$identity.withValue(scope.read.identity) {
            try await WorkspaceContext.$origin.withValue(scope.read.origin) {
                try await WorkspaceContext.$owner.withValue(scope.owner) { try await read() }
            }
        }
    }

    nonisolated static func isUUID(_ value: WorkspaceValue?) -> Bool {
        guard case .string(let raw)? = value else { return false }
        return UUID(uuidString: raw) != nil
    }

    /// A submission of exactly this form and workspace (`models.FormSubmission`), with a usable id and answers.
    nonisolated static func isSubmission(_ row: WorkspaceDocument, formID: String, org: String) -> Bool {
        guard isUUID(row["id"]) else { return false }
        for (key, expected) in [("form_id", formID), ("organization_id", org)] {
            switch row[key] {
            case nil, .null?: continue
            case .string(let value)? where value.lowercased() == expected.lowercased(): continue
            default: return false
            }
        }
        switch row["data"] {
        case nil, .null?, .object?: break
        default: return false
        }
        switch row["created_at"] {
        case nil, .string?: return true
        default: return false
        }
    }

    /// One page of `path` (`forms/<id>`) in `org`. More promised with no way to reach it throws, so a caller never mistakes it for the end.
    static func fetch(_ api: APIClient, path: String, org: String, after: Next?) async throws -> ([WorkspaceDocument], Next?) {
        var query: [String: String?] = ["limit": "100"]
        switch after {
        case .cursor(let cursor): query["cursor"] = cursor
        case .before(let time): query["before"] = time
        case nil: break
        }
        let root: WorkspaceDocument = try await api.get("\(path)/submissions", query: query)
        let formID = String(path.split(separator: "/").last ?? "")
        // A missing or misshapen list, or one foreign row, is not an empty page.
        let data: [WorkspaceDocument]
        switch root["data"] {
        case .null?: data = []
        case .array(let items)?:
            data = try items.map { item in
                guard case .object(let row) = item, isSubmission(row, formID: formID, org: org) else { throw FormPagingIssue.malformed }
                return row
            }
        default: throw FormPagingIssue.malformed
        }
        let pagination = root.object("pagination")
        let hasMore = pagination["has_more"].map { $0 == .bool(true) } ?? root.flag("has_more")
        if !pagination.text("next_cursor").isEmpty { return (data, .cursor(pagination.text("next_cursor"))) }
        // Verbatim, never through Date: that would drop the microseconds the server pages by.
        if hasMore, let last = data.last, !last.text("created_at").isEmpty { return (data, .before(last.text("created_at"))) }
        if hasMore { throw FormPagingIssue.noMarker }
        return (data, nil)
    }
}

extension FormSubmissionsLoader.Next {
    /// One string per marker, so a repeat of either kind is caught.
    var key: String {
        switch self {
        case .cursor(let cursor): "c:" + cursor
        case .before(let time): "b:" + time
        }
    }
}

struct FormSubmissionsView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all, completed, inProgress = "in_progress", junk
        var id: String { rawValue }
        var label: String { self == .inProgress ? "In progress" : rawValue.workspaceLabel }
    }

    /// A delete as confirmed: the rows and the verified form scope they were read under.
    private struct PendingDelete {
        let ids: Set<String>
        let scope: FormSubmissionsLoader.Scope
    }

    /// What one confirmed delete has removed, so a retry after a fresh sign-in skips those.
    @MainActor private final class DeleteProgress {
        var removed = Set<String>()
    }

    @Environment(AppEnvironment.self) private var env
    let store: FormEditorStore
    @State private var loader = FormSubmissionsLoader()
    @State private var filter: Filter = .all
    @State private var search = ""
    @State private var selection = Set<String>()
    @State private var editMode: EditMode = .inactive
    @State private var confirmDelete: PendingDelete?
    @State private var action = WorkspaceAction()
    @State private var export = FormSubmissionsExport()
    /// On screen, so a realtime pulse refreshes now; a covered page catches up when it shows again.
    @State private var visible = false
    @State private var missedPulse = false

    /// Reading and exporting submissions takes `view_contacts`; deleting takes `manage_contacts`.
    private var canRead: Bool { env.session.can(.viewContacts) }
    private var canDelete: Bool { env.session.canAct(.manageContacts) }

    private enum Row: Identifiable {
        case submission(WorkspaceDocument)
        case visitor(WorkspaceDocument)
        var id: String {
            switch self {
            case .submission(let row): "s-\(row.recordID)"
            case .visitor(let row): "v-\(row.text("contact_id"))"
            }
        }
        var time: String {
            switch self {
            case .submission(let row): row.text("created_at")
            case .visitor(let row): row.text("last_seen")
            }
        }
        var submissionID: String? { if case .submission(let row) = self { return row.recordID }; return nil }
        var isJunk: Bool { if case .submission(let row) = self { return row.text("triage") == "junk" }; return false }
        var isSubmission: Bool { if case .submission = self { return true }; return false }
    }

    private var rows: [Row] {
        // Rows read under another member, sign-in, server, form or role never show here.
        guard showsCurrent else { return [] }
        let submitted = Set(loader.rows.map { $0.text("contact_id") }.filter { !$0.isEmpty })
        var out = loader.rows.map(Row.submission)
        out += loader.visitors.filter { !$0.flag("completed") && !submitted.contains($0.text("contact_id")) }.map(Row.visitor)
        return out.sorted { Self.date($0.time) > Self.date($1.time) }
    }

    private func counts(_ rows: [Row]) -> [Filter: Int] {
        let junk = rows.filter(\.isJunk).count
        let completed = rows.filter(\.isSubmission).count - junk
        return [.all: rows.count, .completed: completed, .inProgress: rows.count - completed - junk, .junk: junk]
    }

    private func visible(_ rows: [Row]) -> [Row] {
        let term = search.trimmedField.lowercased()
        return rows.filter { row in
            switch filter {
            case .completed: if !row.isSubmission || row.isJunk { return false }
            case .inProgress: if row.isSubmission { return false }
            case .junk: if !row.isJunk { return false }
            case .all: break
            }
            guard !term.isEmpty else { return true }
            switch row {
            case .submission(let s):
                let answers = s.object("data").values.map { $0.text.isEmpty ? $0.strings.joined(separator: ", ") : $0.text }
                return ([s.text("contact_email"), s.text("contact_name"), s.text("campaign_name")] + answers)
                    .contains { $0.lowercased().contains(term) }
            case .visitor(let v):
                return [v.text("name"), v.text("email"), v.text("campaign")].contains { $0.lowercased().contains(term) }
            }
        }
    }

    var body: some View {
        let all = rows
        let shown = visible(all)
        let tally = counts(all)
        let shownIDs = Set(shown.compactMap(\.submissionID))
        let file = export.file
        withActions(all: all, shown: shown, tally: tally)
            .fileExporter(isPresented: Binding(get: { file != nil }, set: { if !$0 { export.done(file?.id) } }), document: file,
                          contentType: .commaSeparatedText,
                          defaultFilename: FormCSV.safeFileName(store.server.text("name", "form")) + "-submissions.csv") { result in
                // A late answer for an earlier file neither removes nor reports over a newer one.
                let newer = export.file != nil && export.file?.id != file?.id
                export.done(file?.id)
                if !newer, case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                    action.error = error.localizedDescription
                }
            }
            .onChange(of: export.issue) { if let issue = export.issue { action.error = issue; export.issue = nil } }
            .onChange(of: env.session.workspaceOwner) { reset() }
            // Rows read for another form, member, workspace or sign-in, or access lost: nothing from before carries over.
            .onChange(of: loader.scope) { reset() }
            .onChange(of: currentScope) { reset() }
            .onChange(of: canDelete) { if !canDelete { confirmDelete = nil } }
            .onChange(of: canRead) { if !canRead { reset() } }
            .onChange(of: shownIDs) { if !selection.isSubset(of: shownIDs) { selection.formIntersection(shownIDs) } }
            .onDisappear { if export.running { export.cancel() } }
            .workspaceAction(action)
    }

    private func submissionList(all: [Row], shown: [Row], tally: [Filter: Int]) -> some View {
        List(selection: $selection) {
            Section {
                Picker("Status", selection: $filter) {
                    ForEach(Filter.allCases.filter { $0 != .junk || store.server.flag("triage_enabled") || (tally[.junk] ?? 0) > 0 || filter == .junk }) {
                        Text("\($0.label) \(tally[$0] ?? 0)").tag($0)
                    }
                }
                .pickerStyle(.menu)
                Text(status(shown: shown.count, all: all.count))
                    .font(.footnote).foregroundStyle(.secondary)
                if editMode.isEditing {
                    Text(selection.isEmpty ? "Choose responses to export\(canDelete ? " or delete" : "")."
                         : "\(selection.count) selected. Only responses shown here can stay selected.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if export.running {
                    HStack {
                        ProgressView()
                        Text(export.writing ? "Writing \(export.exported.formatted()) submissions to the file…"
                                : "Exporting \(export.exported.formatted()) submissions…").font(.footnote)
                        Spacer()
                        Button("Cancel") { export.cancel() }.font(.footnote.weight(.semibold)).frame(minHeight: 44)
                            .accessibilityLabel("Cancel export")
                    }
                    .accessibilityElement(children: .contain)
                }
            }
            if let issue = loader.issue { issueSection(issue) }
            Section {
                if loader.loaded && shown.isEmpty {
                    Text(all.isEmpty ? (store.isPublished ? "No submissions yet. Share the form or embed it to start collecting responses."
                                        : "Publish the form to start collecting responses.")
                         : "No responses match this filter.")
                        .foregroundStyle(.secondary)
                }
                ForEach(shown) { row in
                    switch row {
                    case .submission(let submission):
                        NavigationLink {
                            FormSubmissionDetail(store: store, loader: loader, submissionID: submission.recordID) { id, scope in
                                loader.removed([id], scope: scope)
                            }
                        } label: { submissionRow(submission) }
                        .tag(submission.recordID)
                        .swipeActions {
                            if canDelete {
                                Button("Delete", role: .destructive) { askDelete([submission.recordID]) }
                            }
                        }
                    case .visitor(let visitor):
                        visitorRow(visitor).selectionDisabled()
                    }
                }
                if loader.next != nil && !loader.failedMore {
                    Button {
                        Task { await loader.more(env.api, store: store, session: env.session) }
                    } label: {
                        if loader.loading { ProgressView().accessibilityLabel("Loading older responses") } else { Text("Load older") }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .disabled(loader.loading)
                }
            }
        }
        .environment(\.editMode, $editMode)
        .searchable(text: $search, prompt: "Search responses")
        .overlay { if !loader.loaded && loader.issue == nil { ProgressView() } }
        .refreshable { await refresh() }
        .task(id: currentScope) { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in Task { await refresh() } }
        // A new submission or a teammate's form change: the shown pages re-read in place, keeping filter, search and selection.
        .onChange(of: env.realtime.pulse(for: .forms)) { livePulse() }
        .onChange(of: loader.loading) { _, loading in if !loading, visible, missedPulse { livePulse() } }
        .onAppear {
            visible = true
            if missedPulse { livePulse() }
        }
        .onDisappear { visible = false }
    }

    private func withActions(all: [Row], shown: [Row], tally: [Filter: Int]) -> some View {
        submissionList(all: all, shown: shown, tally: tally)
            .toolbar {
                ToolbarItemGroup(placement: .secondaryAction) {
                    if canRead {
                        Button("Export all as CSV", systemImage: "square.and.arrow.down") { startExport(nil) }
                            .disabled(!loader.loaded || loader.rows.isEmpty || export.running)
                        if editMode.isEditing, !selection.isEmpty {
                            Button("Export \(selection.count) selected", systemImage: "square.and.arrow.down.on.square") { exportSelected() }
                                .disabled(export.running)
                        }
                        if editMode.isEditing || !loader.rows.isEmpty {
                            Button(editMode.isEditing ? "Done selecting" : "Select", systemImage: "checkmark.circle") {
                                editMode = editMode.isEditing ? .inactive : .active
                                selection = []
                            }
                        }
                    }
                }
                if editMode.isEditing && !selection.isEmpty && canDelete {
                    ToolbarItem(placement: .bottomBar) {
                        Button("Delete \(selection.count)", systemImage: "trash", role: .destructive) { askDelete(selection) }
                            .disabled(action.busy)
                    }
                }
            }
            .confirmationDialog(deleteTitle, isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                                titleVisibility: .visible, presenting: confirmDelete) { pending in
                Button(pending.ids.count == 1 ? "Delete" : "Delete \(pending.ids.count)", role: .destructive) { delete(pending) }
            } message: { _ in
                Text("The contacts they created are kept. This can't be undone.")
            }
    }

    private func status(shown: Int, all: Int) -> String {
        if !loader.loaded { return loader.issue == nil ? "Loading responses…" : "No responses loaded." }
        if loader.complete { return "\(shown) of \(all) responses" }
        let pages = loader.extraPages + 1
        return "\(shown) of \(all) loaded responses, \(pages) \(pages == 1 ? "page" : "pages"). Search, filters and selection cover loaded responses; Export all includes every submission."
    }

    @ViewBuilder private func issueSection(_ issue: String) -> some View {
        Section {
            if loader.broken {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                Button("Reload from the start") { Task { await refresh() } }.disabled(loader.loading)
            } else if loader.failedMore {
                Label("Couldn't load older responses. \(issue)", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                Button {
                    Task { await loader.more(env.api, store: store, session: env.session) }
                } label: {
                    if loader.loading { ProgressView().accessibilityLabel("Loading older responses") } else { Text("Try that page again") }
                }
                .disabled(loader.loading)
            } else {
                Label(loader.loaded ? "Couldn't refresh. Showing what was loaded." : issue, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.negative)
                Button("Try again") { Task { await refresh() } }.disabled(loader.loading)
            }
        }
    }

    private var deleteTitle: String {
        let count = confirmDelete?.ids.count ?? 0
        return count == 1 ? "Delete this submission?" : "Delete \(count) submissions?"
    }

    /// Refreshes once loaded and idle; a pulse during a read, or while covered, waits for it to finish or show.
    private func livePulse() {
        guard canRead, loader.loaded else { return }
        guard visible, !loader.loading else {
            missedPulse = true
            return
        }
        missedPulse = false
        Task { await refresh() }
    }

    private func refresh() async {
        await loader.reload(env.api, store: store, session: env.session)
        await loader.loadVisitors(env.api, store: store, session: env.session)
    }

    /// Anything chosen or produced for what was on screen before ends with it.
    private func reset() {
        export.cancel()
        confirmDelete = nil
        selection = []
        editMode = .inactive
    }

    /// The verified scope of the form on screen now; nil while none is.
    private var currentScope: FormSubmissionsLoader.Scope? { FormSubmissionsLoader.Scope(store, env.session) }

    /// The rows on screen were read for the form, member, sign-in, server and access verified now.
    private var showsCurrent: Bool {
        guard let scope = loader.scope else { return false }
        return scope == currentScope
    }

    private func askDelete(_ ids: Set<String>) {
        guard canDelete, !action.busy, !ids.isEmpty, showsCurrent, let scope = loader.scope,
              ids.allSatisfy({ id in loader.rows.contains { $0.recordID == id } }) else { return }
        confirmDelete = PendingDelete(ids: ids, scope: scope)
    }

    /// Whether a confirmed delete may still send: same verified scope, rows and delete access.
    private func stillCurrent(_ pending: PendingDelete) -> Bool {
        canDelete && loader.scope == pending.scope && pending.scope.current(store, env.session)
    }

    private func delete(_ pending: PendingDelete) {
        confirmDelete = nil
        guard stillCurrent(pending) else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        let progress = DeleteProgress()
        let api = env.api
        action.run({
            var failures = 0
            for id in pending.ids.sorted() where !progress.removed.contains(id) {
                // Each item, a fresh-sign-in retry included, goes out only under the scope it was confirmed in.
                let identity = await api.identity
                guard identity == pending.scope.read.identity, stillCurrent(pending) else {
                    settle(progress.removed, scope: pending.scope)
                    throw WorkspaceIssue("\(progress.removed.count) of \(pending.ids.count) deleted. The form, workspace, account or your access changed, so the rest weren't deleted.")
                }
                do {
                    try await api.change(.delete, "\(pending.scope.path)/submissions/\(id)")
                    progress.removed.insert(id)
                } catch let APIError.server(status, _) where status == 404 {
                    progress.removed.insert(id)
                } catch {
                    // A fresh sign-in, a refusal or a switch stops the rest; what was deleted is shown as deleted first.
                    if Self.stopsAll(error) {
                        settle(progress.removed, scope: pending.scope)
                        throw error
                    }
                    failures += 1
                }
            }
            settle(progress.removed, scope: pending.scope)
            if failures > 0 {
                throw WorkspaceIssue("\(progress.removed.count) of \(pending.ids.count) deleted. \(failures) couldn't be deleted and stay selected, so you can try again.")
            }
        }, in: pending.scope.owner.orgID)
    }

    private static func stopsAll(_ error: Error) -> Bool {
        switch error {
        case is CancellationError, is RequestScopeError: return true
        case let failure as APIError:
            if failure.code == "reauth_required" { return true }
            switch failure {
            case .unauthorized, .notConfigured, .rateLimited: return true
            case .server(let status, _): return status == 403 || status == 401 || status == 429
            default: return false
            }
        default: return false
        }
    }

    private func settle(_ removed: Set<String>, scope: FormSubmissionsLoader.Scope) {
        loader.removed(removed, scope: scope)
        guard loader.scope == scope else { return }
        selection.subtract(removed)
        if selection.isEmpty { editMode = .inactive }
    }

    /// The selected rows exactly as loaded; a selection that no longer matches them exports nothing.
    private func exportSelected() {
        let chosen = loader.rows.filter { selection.contains($0.recordID) }
        guard !chosen.isEmpty, chosen.count == selection.count else {
            action.error = "Some selected responses are no longer loaded, so nothing was exported. Check the selection and try again."
            return
        }
        startExport(chosen)
    }

    private func startExport(_ rows: [WorkspaceDocument]?) {
        guard canRead, showsCurrent, let scope = loader.scope else { return }
        export.start(env.api, path: scope.path, owner: scope.owner, identity: scope.read.identity, fields: store.server.rows("fields"),
                     name: store.server.text("name", "form"), only: rows)
    }

    private func submissionRow(_ s: WorkspaceDocument) -> some View {
        let email = FormSubmissionDetail.answerEmail(s, fields: store.server.rows("fields"))
        let title = s.firstText(["contact_name", "contact_email"], fallback: email.isEmpty ? "Anonymous response" : email)
        let triage = s.text("triage")
        let pages = FormPaging.pages(store.server.rows("fields")).count
        let detail = [triage.isEmpty ? "Completed" : FormSubmissionDetail.triageLabel(triage),
                      pages > 1 ? "\(pages)/\(pages) pages" : "", s.text("campaign_name")]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return WorkspaceRow(title, detail, symbol: triage == "junk" ? "trash.circle" : "checkmark.circle.fill",
                            color: triage == "junk" ? WTheme.negative : WTheme.positive, value: Self.relative(s.text("created_at")))
    }

    @ViewBuilder private func visitorRow(_ v: WorkspaceDocument) -> some View {
        let pages = max(FormPaging.pages(store.server.rows("fields")).count, 1)
        let row = WorkspaceRow(v.firstText(["name", "email"], fallback: "Contact"),
                               ["In progress · page \(min(v.int("furthest_page") + 1, pages)) of \(pages)", v.text("campaign")]
                                .filter { !$0.isEmpty }.joined(separator: " · "),
                               symbol: "hourglass", color: WTheme.warning, value: Self.relative(v.text("last_seen")))
        if !v.text("contact_id").isEmpty && env.session.can(.viewContacts) {
            NavigationLink { FormLinkedRecord(kind: .contact, id: v.text("contact_id")) } label: { row }
        } else {
            row
        }
    }

    nonisolated static func date(_ raw: String) -> Date {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw)) ?? .distantPast
    }

    static func relative(_ raw: String) -> String {
        let date = date(raw)
        return date == .distantPast ? "" : date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }
}

/// One submission: answers by field, who sent it, how they arrived and its triage verdict.
struct FormSubmissionDetail: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: FormEditorStore
    let loader: FormSubmissionsLoader
    let submissionID: String
    /// Called with the submission id and the verified scope it was actually deleted under.
    var deleted: (String, FormSubmissionsLoader.Scope) -> Void
    @State private var action = WorkspaceAction()
    /// The response, form and workspace the open prompt is about, fixed when it was asked.
    @State private var asked: WorkspaceAsk<Target>?

    private struct Target: Equatable {
        let scope: FormSubmissionsLoader.Scope
        let submissionID: String
    }

    /// The scope the loaded rows were read under, while the form is still verified for it.
    private var scope: FormSubmissionsLoader.Scope? {
        guard let scope = loader.scope, scope.current(store, env.session) else { return nil }
        return scope
    }

    /// The submission as currently loaded for the verified scope; nil once it is gone, revoked or read for another.
    private var submission: WorkspaceDocument? {
        guard scope != nil, FormSubmissionsLoader.isUUID(.string(submissionID)) else { return nil }
        return loader.rows.first { $0.recordID == submissionID }
    }

    /// Deleting is offered only for a well-formed response of the verified form, with delete access.
    private var canDelete: Bool {
        env.session.canAct(.manageContacts) && submission != nil
    }

    static func triageLabel(_ value: String) -> String {
        value == "job_seeker" ? "Job seeker" : value.workspaceLabel
    }

    static func answerEmail(_ s: WorkspaceDocument, fields: [WorkspaceDocument]) -> String {
        let data = s.object("data")
        for field in fields where field.text("type") == "email" || field.text("map_to") == "email" {
            if !data.text(field.recordID).isEmpty { return data.text(field.recordID) }
        }
        return ""
    }

    var body: some View {
        Group {
            if let submission {
                content(submission)
            } else {
                ContentUnavailableView("Response unavailable", systemImage: "exclamationmark.triangle",
                                       description: Text("It was deleted, or the form, workspace, account or your access changed. Go back to the responses to see what's current."))
            }
        }
        .confirmationDialog(asked?.message ?? "Delete this response?", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                            titleVisibility: .visible, presenting: asked) { ask in
            Button("Delete", role: .destructive) { confirmDelete(ask) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Only this response is deleted. The contact it created is kept. This can't be undone.")
        }
        .onChange(of: env.session.shellIdentity) { asked = nil }
        .onChange(of: env.session.currentOrgID) { asked = nil }
        .onChange(of: scope) { asked = nil }
        .onChange(of: submission == nil) { if submission == nil { asked = nil } }
        .workspaceAction(action)
    }

    private func content(_ submission: WorkspaceDocument) -> some View {
        let fields = store.server.rows("fields")
        let data = submission.object("data")
        let known = fields.filter { FormBlockKind(field: $0).isInput }
        let orphaned = data.keys.filter { key in !known.contains { $0.recordID == key } }.sorted()
        return List {
            Section("Answers") {
                ForEach(known, id: \.recordID) { field in
                    if let value = data[field.recordID] { answer(field.text("label", field.recordID), value) }
                }
                ForEach(orphaned, id: \.self) { key in
                    if let value = data[key] { answer("\(key) (removed field)", value) }
                }
                if data.isEmpty { Text("No answers were recorded.").foregroundStyle(.secondary) }
            }
            Section("Contact") {
                if !submission.text("contact_id").isEmpty && env.session.can(.viewContacts) {
                    NavigationLink { FormLinkedRecord(kind: .contact, id: submission.text("contact_id")) } label: {
                        WorkspaceRow(submission.firstText(["contact_name", "contact_email"], fallback: "Open contact"),
                                     submission.text("contact_name").isEmpty ? "" : submission.text("contact_email"), symbol: "person.crop.circle")
                    }
                } else if submission.text("triage") == "junk" {
                    Text("Triaged as junk, so no contact was created.").foregroundStyle(.secondary)
                } else {
                    Text("No contact. Add an email field so submissions become contacts.").foregroundStyle(.secondary)
                }
            }
            Section("Attribution") {
                if !submission.text("campaign_id").isEmpty {
                    if env.session.can(.viewCampaigns) {
                        NavigationLink { FormLinkedRecord(kind: .campaign, id: submission.text("campaign_id")) } label: {
                            LabeledContent("Campaign", value: submission.text("campaign_name", "Open campaign"))
                        }
                    } else {
                        LabeledContent("Campaign", value: submission.text("campaign_name", "A campaign"))
                    }
                }
                let source = submission.text("source_url")
                if !source.isEmpty {
                    LabeledContent("Page") { Text(source).font(.footnote).textSelection(.enabled).multilineTextAlignment(.trailing) }
                }
                LabeledContent("Submitted") {
                    Text(FormSubmissionsView.date(submission.text("created_at")).formatted(date: .abbreviated, time: .standard))
                }
                if !submission.text("triage").isEmpty {
                    LabeledContent("Triage") {
                        let confidence = submission["triage_confidence"].flatMap { value -> String? in
                            guard case .number(let n) = value, n > 0 else { return nil }
                            return NSDecimalNumber(decimal: n).doubleValue.formatted(.percent.precision(.fractionLength(0)))
                        }
                        Text(Self.triageLabel(submission.text("triage")) + (confidence.map { " · \($0) confident" } ?? ""))
                    }
                }
            }
            if canDelete, let scope {
                Section {
                    Button("Delete submission", systemImage: "trash", role: .destructive) {
                        guard !action.busy else { return }
                        let target = Target(scope: scope, submissionID: submission.recordID)
                        asked = WorkspaceAsk(target, message: "Delete this response from \(store.server.text("name", "this form"))?", session: env.session)
                    }
                }
            }
        }
        .navigationTitle(submission.firstText(["contact_name", "contact_email"], fallback: "Response"))
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Whether the asked delete may still go out: same verified scope, the response still loaded, delete access.
    private func stillCurrent(_ target: Target) -> Bool {
        canDelete && scope == target.scope && submission?.recordID == target.submissionID
    }

    /// Deletes exactly the response the prompt named, in the form and workspace it was asked in.
    private func confirmDelete(_ ask: WorkspaceAsk<Target>) {
        asked = nil
        guard !action.busy else { return }
        guard ask.current(env.session), ask.org == ask.value.scope.owner.orgID, stillCurrent(ask.value) else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        let target = ask.value
        let api = env.api
        action.run({
            // Rechecked on every run, a fresh-sign-in retry included.
            let identity = await api.identity
            guard identity == target.scope.read.identity, stillCurrent(target) else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
            do {
                try await api.change(.delete, "\(target.scope.path)/submissions/\(target.submissionID)")
            } catch let APIError.server(status, _) where status == 404 {
                // Already gone, which is what was asked for.
            }
            deleted(target.submissionID, target.scope)
            dismiss()
        }, in: target.scope.owner.orgID)
    }

    private func answer(_ label: String, _ value: WorkspaceValue) -> some View {
        let text = value.items.isEmpty ? value.text : value.strings.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            Text(text.isEmpty ? "–" : text).textSelection(.enabled)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

enum FormCSV {
    /// One row per submission, one column per field; cells a spreadsheet would run as a formula are neutralized.
    static func build(fields: [WorkspaceDocument], rows: [WorkspaceDocument]) -> Data {
        let inputs = fields.filter { FormBlockKind(field: $0).isInput }
        var extra: [String] = []
        for row in rows {
            for key in row.object("data").keys.sorted() where !inputs.contains(where: { $0.recordID == key }) && !extra.contains(key) {
                extra.append(key)
            }
        }
        var data = Data("\u{FEFF}".utf8) + header(inputs: inputs, extra: extra)
        for row in rows { data += line(row, inputs: inputs, extra: extra) }
        return data
    }

    static func header(inputs: [WorkspaceDocument], extra: [String]) -> Data {
        record(["Submitted at", "Contact", "Email", "Campaign", "Triage", "Source"] + inputs.map { $0.text("label", $0.recordID) } + extra)
    }

    static func line(_ row: WorkspaceDocument, inputs: [WorkspaceDocument], extra: [String]) -> Data {
        let data = row.object("data")
        let answers = (inputs.map(\.recordID) + extra).map { key -> String in
            guard let value = data[key] else { return "" }
            return value.items.isEmpty ? value.text : value.strings.joined(separator: "; ")
        }
        return record([row.text("created_at"), row.text("contact_name"), row.text("contact_email"), row.text("campaign_name"),
                       row.text("triage"), row.text("source_url")] + answers)
    }

    /// A form name as a file name: no path separators or control characters.
    static func safeFileName(_ name: String) -> String {
        let cleaned = String(name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || " -_".unicodeScalars.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "form" : String(cleaned.prefix(80))
    }

    private static func record(_ values: [String]) -> Data {
        Data((values.map(cell).joined(separator: ",") + "\r\n").utf8)
    }

    private static func cell(_ raw: String) -> String {
        var value = raw
        // Leading characters a spreadsheet treats as a formula, including after spaces.
        if let first = value.drop(while: { $0 == " " }).first, "=+-@\t\r".contains(first) {
            value = "'" + value
        }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

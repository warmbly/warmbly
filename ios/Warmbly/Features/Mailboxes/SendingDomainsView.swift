import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Sending domains: DNS auth, tracking host, root redirect and vendor abilities; every route needs MANAGE_EMAILS.
struct SendingDomainsView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var search = ""
    @State private var filter = "all"
    @State private var authFilter = "any"
    @State private var trackingFilter = "any"
    @State private var redirectFilter = "any"
    @State private var sort = DomainSort.name
    /// Names of the open workspace's store domains (bought or connected in Warmbly); nil until read, or when the store is unavailable.
    @State private var purchased: Set<String>?
    @State private var purchasedIssue: String?
    /// The store list ended before its last page, so some purchased names may be missing.
    @State private var purchasedPartial = false
    @State private var selecting = false
    /// Lowercased names; kept across searches and filters, dropped when a domain leaves the list.
    @State private var selection: Set<String> = []
    /// The rows on screen, for actions started outside the list content.
    @State private var listed: [WorkspaceDocument] = []
    @State private var cloud = RedirectCloud()
    @State private var request: DomainActionRequest?
    @State private var bulk: DomainBulkIntent?
    @State private var opened: String?
    @State private var readAction = WorkspaceAction()
    @State private var exportFile: FormCSVFileURL?

    /// Never in a workspace a reseller manages: its domains come from the reseller, not the store (as on the web).
    private var showPurchased: Bool {
        env.session.partnerManaged == nil && (!(purchased ?? []).isEmpty || (filter == "purchased" && purchasedIssue != nil))
    }

    private var canEdit: Bool { env.session.canAct(.manageEmails) }
    private var selectedRows: [WorkspaceDocument] { listed.filter { selection.contains($0.text("domain").lowercased()) } }
    private var refined: Bool { authFilter != "any" || trackingFilter != "any" || redirectFilter != "any" }

    var body: some View {
        WorkspaceScreen("Sending domains", .init("emails/domains")) {
            filterSection
        } content: { page, _ in
            let all = page.rows
            let rows = DomainSort.apply(sort, all.filter(shows))
            if !all.isEmpty { summary(all) }
            RedirectRescueSection(rows: all, cloud: cloud) { request = DomainActionRequest(action: .serveFromCloud, rows: $0) }
            if selecting { selectionSection(all: all, shown: rows) }
            toolsSection(all)
            if filter == "purchased" && showPurchased { purchasedSection }
            Section {
                WorkspaceRows(rows, empty: emptyText(all)) { row in domainRow(row) }
            } header: {
                Text("Domains · mailboxes")
            }
            .onChange(of: all, initial: true) {
                listed = all
                let names = Set(all.map { $0.text("domain").lowercased() })
                if !selection.isSubset(of: names) { selection.formIntersection(names) }
            }
        }
        .searchable(text: $search, prompt: "Domain, host or website")
        .toolbar { toolbar }
        .navigationDestination(item: $opened) { SendingDomainDetail(domain: $0) }
        .navigationDestination(item: $bulk) { intent in
            DomainBulkSetupView(domains: intent.rows, preselected: intent.names, parts: intent.parts)
        }
        .sheet(item: $request) { request in
            DomainActionSheet(request: request, cloud: cloud) { succeeded in selection.subtract(succeeded) }
        }
        .fileExporter(isPresented: Binding(get: { exportFile != nil }, set: { if !$0 { finishExport() } }), document: exportFile,
                      contentType: .commaSeparatedText,
                      defaultFilename: exportFile?.url.deletingPathExtension().lastPathComponent ?? "sending-domains") { result in
            if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled { readAction.error = error.localizedDescription }
            finishExport()
        }
        .workspaceAction(readAction)
        .redirectCloud($cloud, env: env)
        .task(id: env.session.currentOrgID) {
            purchased = nil
            purchasedIssue = nil
            purchasedPartial = false
            await loadPurchased()
        }
        .onChange(of: env.session.currentOrgID) {
            selection = []
            selecting = false
            request = nil
            finishExport()
        }
        .onChange(of: showPurchased) { _, shown in if !shown && filter == "purchased" { filter = "all" } }
        .onDisappear { finishExport() }
    }

    // MARK: Filters

    @ViewBuilder private var filterSection: some View {
        Section {
            if typeSize.isAccessibilitySize { showPicker.pickerStyle(.menu) } else { showPicker.pickerStyle(.segmented) }
            Menu {
                Picker("Authentication", selection: $authFilter) {
                    Text("Any authentication").tag("any")
                    Text("Authenticated").tag("passing")
                    Text("Failing").tag("failing")
                    Text("Not checked").tag("unknown")
                }
                .pickerStyle(.menu)
                Picker("Tracking", selection: $trackingFilter) {
                    Text("Any tracking").tag("any")
                    Text("Own host").tag("live")
                    Text("Some mailboxes").tag("partial")
                    Text("Waiting for DNS").tag("pending")
                    Text("Shared host").tag("none")
                }
                .pickerStyle(.menu)
                Picker("Redirect", selection: $redirectFilter) {
                    Text("Any redirect").tag("any")
                    Text("Redirecting").tag("live")
                    Text("Forwarded by vendor").tag("vendor")
                    Text("Not reaching visitors").tag("blocked")
                    Text("Waiting").tag("pending")
                    Text("None").tag("none")
                }
                .pickerStyle(.menu)
                Picker("Sort", selection: $sort) {
                    ForEach(DomainSort.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)
            } label: {
                Label(refined ? "Filtered · sorted by \(sort.label.lowercased())" : "Filter and sort · \(sort.label.lowercased())",
                      systemImage: refined ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .frame(minHeight: 44, alignment: .leading)
            }
            if refined {
                Button("Clear state filters", systemImage: "xmark.circle") {
                    authFilter = "any"
                    trackingFilter = "any"
                    redirectFilter = "any"
                }
                .frame(minHeight: 44)
            }
        }
    }

    private var showPicker: some View {
        Picker("Show", selection: $filter) {
            Text("All").tag("all")
            Text("Attention").tag("attention")
            Text("Vendor").tag("vendor")
            if showPurchased { Text("Purchased").tag("purchased") }
        }
    }

    private func shows(_ row: WorkspaceDocument) -> Bool {
        let matched: Bool
        switch filter {
        case "attention": matched = SendingDomain.needsAttention(row)
        case "vendor": matched = !SendingDomain.vendor(row).isEmpty
        // A purchased list that failed or is still loading shows nothing, never every domain.
        case "purchased": matched = purchased?.contains(row.text("domain").lowercased()) ?? false
        default: matched = true
        }
        guard matched else { return false }
        let auth = row.text("auth_state", "unknown")
        if authFilter != "any" && (authFilter == "unknown" ? ["passing", "failing"].contains(auth) : auth != authFilter) { return false }
        if trackingFilter != "any" && SendingDomain.trackingState(row) != trackingFilter { return false }
        if redirectFilter != "any" && SendingDomain.redirectState(row) != redirectFilter { return false }
        let query = search.trimmedField
        guard !query.isEmpty else { return true }
        let haystack = [row.text("domain"), row.object("redirect").text("target_url"), row.object("vendor_domain").text("forwarding"),
                        SendingDomain.vendor(row)] + row.rows("tracking_domains").map { $0.text("host") }
        return haystack.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private func emptyText(_ all: [WorkspaceDocument]) -> String {
        if all.isEmpty { return "No sending domains yet. Connect a mailbox and its domain appears here." }
        if filter == "purchased" {
            if purchasedIssue != nil && purchased == nil { return "The purchased domains could not be read, so none are shown." }
            if purchased == nil { return "Reading the purchased domains…" }
            return "No purchased domain sends mail yet. Connect its mailboxes and it appears here."
        }
        return "No domain matches."
    }

    // MARK: Sections

    private func summary(_ rows: [WorkspaceDocument]) -> some View {
        Section {
            LabeledContent("Authenticated", value: "\(rows.filter { $0.text("auth_state") == "passing" }.count) of \(rows.count)")
            LabeledContent("Own tracking host", value: "\(rows.filter { SendingDomain.trackingState($0) == "live" }.count)")
            LabeledContent("Redirecting visitors", value: "\(rows.filter { ["live", "vendor"].contains(SendingDomain.redirectState($0)) }.count)")
            LabeledContent("Needs attention", value: "\(rows.filter(SendingDomain.needsAttention).count)")
        }
    }

    private func toolsSection(_ all: [WorkspaceDocument]) -> some View {
        Section {
            if canEdit && !all.isEmpty {
                NavigationLink { DomainBulkSetupView(domains: all) } label: {
                    WorkspaceRow("Set up several domains", "Choose from the whole list: tracking hosts and redirects, per domain where needed", symbol: "square.grid.3x3")
                }
            }
            if env.session.can(.manageSettings) {
                NavigationLink { WarmupRoutingView() } label: {
                    WorkspaceRow("Warmup routing", "Prefer or exclude partners by domain or provider", symbol: "arrow.triangle.branch")
                }
            }
        }
    }

    @ViewBuilder private var purchasedSection: some View {
        Section {
            if let purchasedIssue {
                Label(purchasedIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                Button("Try again", systemImage: "arrow.clockwise") { Task { await loadPurchased() } }.frame(minHeight: 44)
            }
            if purchasedPartial {
                Text("Only part of the purchased list could be read, so some purchased domains may be missing here.")
                    .font(.subheadline).foregroundStyle(WTheme.warning)
            }
            NavigationLink { StoreDomainsView() } label: {
                WorkspaceRow("Purchased domains", "Forwarding, mailboxes and connection", symbol: "cart")
            }
            NavigationLink { MailboxResourcesView() } label: {
                WorkspaceRow("Store and cloud", "Everything bought or connected in Warmbly", symbol: "shippingbox")
            }
        } footer: {
            Text("Renewals, auto-renew and the balance are read only in the app.")
        }
    }

    @ViewBuilder private func selectionSection(all: [WorkspaceDocument], shown: [WorkspaceDocument]) -> some View {
        let shownNames = Set(shown.map { $0.text("domain").lowercased() })
        let hidden = selection.subtracting(shownNames).count
        let allShown = !shown.isEmpty && shownNames.isSubset(of: selection)
        Section {
            LabeledContent("Selected", value: "\(selection.count) of \(all.count)")
            if hidden > 0 {
                Text("\(hidden) selected \(hidden == 1 ? "domain is" : "domains are") not shown by the search or filters, and still included.")
                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            }
            Button(allShown ? "Deselect the \(shown.count) shown" : "Select the \(shown.count) shown",
                   systemImage: allShown ? "minus.circle" : "checkmark.circle") {
                if allShown { selection.subtract(shownNames) } else { selection.formUnion(shownNames) }
            }
            .disabled(shown.isEmpty).frame(minHeight: 44)
            if !selection.isEmpty {
                Button("Clear selection", systemImage: "xmark.circle") { selection = [] }.frame(minHeight: 44)
                Menu { actions(selectedRows) } label: {
                    Label("Act on \(selection.count) selected", systemImage: "ellipsis.circle").frame(minHeight: 44, alignment: .leading)
                }
            }
        } header: {
            Text("Selection")
        } footer: {
            Text("Actions here apply to the selected domains only. Set up several domains starts from the whole list.")
        }
    }

    // MARK: Rows

    private func domainRow(_ row: WorkspaceDocument) -> some View {
        let domain = row.text("domain")
        let picked = selection.contains(domain.lowercased())
        return HStack(spacing: 8) {
            Button {
                if selecting { toggle(domain) } else { opened = domain }
            } label: {
                HStack(spacing: 10) {
                    if selecting {
                        Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                            .font(.title3).foregroundStyle(picked ? WTheme.accentDeep : WTheme.inkTertiary)
                            .accessibilityHidden(true)
                    }
                    WorkspaceRow(domain, SendingDomain.rowSummary(row), symbol: "globe",
                                 color: SendingDomain.needsAttention(row) ? WTheme.warning : WTheme.accentDeep,
                                 value: "\(row.int("mailboxes"))")
                    if !selecting {
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(WTheme.inkTertiary)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selecting && picked ? .isSelected : [])
            .accessibilityHint(selecting ? (picked ? "Removes it from the selection" : "Adds it to the selection") : "Opens the domain. \(row.int("mailboxes")) mailboxes")
            Menu { rowMenu(row) } label: {
                Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(WTheme.accentDeep)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Actions for \(domain)")
        }
        .contextMenu { rowMenu(row) }
    }

    private func toggle(_ domain: String) {
        let name = domain.lowercased()
        if selection.contains(name) { selection.remove(name) } else { selection.insert(name) }
    }

    @ViewBuilder private func rowMenu(_ row: WorkspaceDocument) -> some View {
        let name = row.text("domain").lowercased()
        Button(selection.contains(name) ? "Deselect" : "Select", systemImage: selection.contains(name) ? "minus.circle" : "checkmark.circle") {
            selecting = true
            toggle(name)
        }
        Button("Open", systemImage: "arrow.right.circle") { opened = row.text("domain") }
        if canEdit && !SendingDomain.noDNSControl(row.text("domain")) {
            Button("Set up tracking host", systemImage: "cursorarrow.click") { openBulk([row], parts: [.tracking]) }
            Button("Set up redirect", systemImage: "globe") { openBulk([row], parts: [.redirect]) }
        }
        actions([row])
    }

    /// The dashboard selection bar's actions, for the given rows.
    @ViewBuilder private func actions(_ rows: [WorkspaceDocument]) -> some View {
        if canEdit && rows.count > 1 {
            Button("Set up tracking hosts", systemImage: "cursorarrow.click") { openBulk(rows, parts: [.tracking]) }
            Button("Set up redirects", systemImage: "globe") { openBulk(rows, parts: [.redirect]) }
            Divider()
        }
        if canEdit {
            Button("Check DNS now", systemImage: "arrow.clockwise") { request = DomainActionRequest(action: .check, rows: rows) }
        }
        Button("Copy DNS records to add", systemImage: "doc.on.doc") { copyRecords(rows) }
        Button("Export as CSV", systemImage: "square.and.arrow.down") { export(rows) }
        if canEdit {
            Divider()
            Button("Clear tracking host", systemImage: "trash", role: .destructive) { request = DomainActionRequest(action: .clearTracking, rows: rows) }
                .disabled(!rows.contains { !$0.rows("tracking_domains").isEmpty })
            Button("Remove redirect", systemImage: "trash", role: .destructive) { request = DomainActionRequest(action: .removeRedirects, rows: rows) }
                .disabled(!rows.contains { SendingDomain.redirectState($0) != "none" })
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if !listed.isEmpty {
            ToolbarItem(placement: .topBarTrailing) {
                Button(selecting ? "Done" : "Select") {
                    selecting.toggle()
                    if !selecting { selection = [] }
                }
            }
        }
        if selecting && !selection.isEmpty {
            ToolbarItemGroup(placement: .bottomBar) {
                if canEdit {
                    Button("Tracking", systemImage: "cursorarrow.click") { openBulk(selectedRows, parts: [.tracking]) }
                    Spacer()
                    Button("Redirect", systemImage: "globe") { openBulk(selectedRows, parts: [.redirect]) }
                    Spacer()
                }
                Menu { actions(selectedRows) } label: { Label("More for \(selection.count) selected", systemImage: "ellipsis.circle") }
            }
        }
    }

    // MARK: Actions

    /// Opens the existing bulk setup with exactly these names picked; the whole list stays available there.
    private func openBulk(_ rows: [WorkspaceDocument], parts: Set<DomainBulkPart.Kind>) {
        let names = rows.map { $0.text("domain") }.filter { !SendingDomain.noDNSControl($0) }
        guard !names.isEmpty else {
            readAction.notice = "Nobody can add DNS records to \(rows.count == 1 ? "this domain" : "these domains"), so \(rows.count == 1 ? "it keeps" : "they keep") the shared tracking host."
            return
        }
        bulk = DomainBulkIntent(rows: listed, names: names, parts: parts)
    }

    /// Copies the records still to add, with the CNAME target the server names; nothing is guessed.
    private func copyRecords(_ rows: [WorkspaceDocument]) {
        let pending = DomainRecords.pending(rows)
        guard !pending.hosts.isEmpty || !pending.other.isEmpty else {
            readAction.notice = "Nothing is left to add on \(rows.count == 1 ? "this domain" : "these domains")."
            return
        }
        let api = env.api
        let action = readAction
        readAction.run({
            var lines: [DomainRecords.Line] = []
            var note = ""
            if let first = pending.hosts.first {
                do {
                    let value: WorkspaceValue = try await api.request(.get, "emails/domains/\(first.domain)/tracking-suggestion", timeout: DomainTimeout.vendor)
                    let target = value.record.text("cname_target")
                    if target.isEmpty {
                        note = " This instance names no tracking target, so CNAME records were left out."
                    } else {
                        lines += pending.hosts.map { DomainRecords.Line(domain: $0.domain, type: "CNAME", name: $0.host, value: target) }
                        note = " A new tracking host may also need an ownership TXT record, shown when it is saved on its domain."
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    note = " The CNAME target could not be read (\(error.localizedDescription)), so CNAME records were left out."
                }
            }
            lines += pending.other
            guard !lines.isEmpty else { throw WorkspaceIssue("Nothing was copied." + note) }
            UIPasteboard.general.string = DomainRecords.text(lines)
            action.notice = "Copied \(lines.count) \(lines.count == 1 ? "record" : "records"), ready to paste into a sheet." + note
        }, in: env.session.currentOrgID, announce: false)
    }

    private func export(_ rows: [WorkspaceDocument]) {
        finishExport()
        do {
            exportFile = FormCSVFileURL(url: try DomainCSV.write(rows))
        } catch {
            readAction.error = "The CSV could not be written: \(error.localizedDescription)"
        }
    }

    /// Removes the export's temporary folder, after the exporter is done or abandoned.
    private func finishExport() {
        guard let file = exportFile else { return }
        exportFile = nil
        try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
    }

    /// Every page of the store's list, read only; a failed read keeps the last names and says so.
    private func loadPurchased() async {
        guard StoreAccess(env.session).read, env.session.partnerManaged == nil, let owner = env.session.workspaceOwner else { return }
        let api = env.api
        do {
            let read = try await WorkspaceContext.$owner.withValue(owner) {
                try await WorkspaceQuery("store/domains", query: ["limit": "100"]).fetchEvery(api, maxPages: 50)
            }
            guard owner == env.session.workspaceOwner, !Task.isCancelled else { return }
            purchased = Set(read.rows.map { $0.text("name").lowercased() }.filter { !$0.isEmpty })
            purchasedPartial = !read.complete
            purchasedIssue = nil
        } catch is CancellationError {
            return
        } catch {
            guard owner == env.session.workspaceOwner, !Task.isCancelled else { return }
            purchasedIssue = "The purchased domains could not be read: \(error.localizedDescription)"
        }
    }
}

/// How the list is ordered.
enum DomainSort: String, CaseIterable {
    case name, mailboxes, attention

    var label: String {
        switch self {
        case .name: "Name"
        case .mailboxes: "Most mailboxes"
        case .attention: "Needs attention first"
        }
    }

    static func apply(_ sort: DomainSort, _ rows: [WorkspaceDocument]) -> [WorkspaceDocument] {
        rows.sorted { a, b in
            let byName = a.text("domain").localizedStandardCompare(b.text("domain")) == .orderedAscending
            switch sort {
            case .name: return byName
            case .mailboxes: return a.int("mailboxes") != b.int("mailboxes") ? a.int("mailboxes") > b.int("mailboxes") : byName
            case .attention:
                let x = SendingDomain.needsAttention(a), y = SendingDomain.needsAttention(b)
                return x != y ? x : byName
            }
        }
    }
}

/// The bulk setup opened from the list, with the rows read there and the names picked.
struct DomainBulkIntent: Identifiable, Hashable {
    let id = UUID()
    let rows: [WorkspaceDocument]
    let names: [String]
    let parts: Set<DomainBulkPart.Kind>

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}


/// Derived states, read the way `web/src/components/app/emails/domains/rules.ts` reads them.
enum SendingDomain {
    static func noDNSControl(_ domain: String) -> Bool { domain.lowercased().hasSuffix(".onmicrosoft.com") }

    /// "live", "partial", "pending" or "none".
    static func trackingState(_ row: WorkspaceDocument) -> String {
        let hosts = row.rows("tracking_domains")
        if hosts.isEmpty { return "none" }
        if hosts.contains(where: { !$0.flag("verified") }) { return "pending" }
        return hosts.reduce(0) { $0 + $1.int("mailboxes") } >= row.int("mailboxes") ? "live" : "partial"
    }

    static func redirectBlocked(_ redirect: WorkspaceDocument) -> Bool {
        redirect.flag("verified") && ["not_reaching", "https_error"].contains(redirect.object("reach").text("status"))
    }

    /// "live", "blocked", "vendor", "pending" or "none".
    static func redirectState(_ row: WorkspaceDocument) -> String {
        let redirect = row.object("redirect")
        if !redirect.isEmpty, redirect["target_active"] == .bool(false) { return "pending" }
        if redirect.flag("verified") { return redirectBlocked(redirect) ? "blocked" : "live" }
        if !row.object("vendor_domain").text("forwarding").isEmpty { return "vendor" }
        return redirect.isEmpty ? "none" : "pending"
    }

    static func needsAttention(_ row: WorkspaceDocument) -> Bool {
        let tracking = trackingState(row)
        let redirect = redirectState(row)
        return row.text("auth_state") == "failing" || tracking == "pending" || tracking == "partial" || redirect == "pending" || redirect == "blocked"
    }

    static func vendor(_ row: WorkspaceDocument) -> String {
        row.object("vendor_domain").text("vendor", row.strings("vendors").first ?? "")
    }

    static func vendorCanCNAME(_ vendor: WorkspaceDocument) -> Bool {
        vendor.flag("can_dns") && vendor.strings("dns_types").contains { $0.uppercased() == "CNAME" }
    }

    static func authLabel(_ state: String) -> String {
        switch state {
        case "passing": "Authenticated"
        case "failing": "Authentication failing"
        default: "Not checked yet"
        }
    }

    static func trackingLabel(_ row: WorkspaceDocument) -> String {
        let hosts = row.rows("tracking_domains")
        switch trackingState(row) {
        case "live": return hosts.first?.text("host") ?? "Own host"
        case "partial": return "\(hosts.reduce(0) { $0 + $1.int("mailboxes") }) of \(row.int("mailboxes")) mailboxes on own host"
        case "pending": return "Tracking host waiting for DNS"
        default: return "Shared tracking host"
        }
    }

    static func redirectLabel(_ row: WorkspaceDocument) -> String {
        let redirect = row.object("redirect")
        if !redirect.isEmpty, redirect["target_active"] == .bool(false) {
            return redirect.object("website").flag("verified") || redirect.object("website").object("record").isEmpty ? "Redirect not in use" : "Confirm the website"
        }
        switch redirectState(row) {
        case "live": return "Redirects to " + short(redirect.text("target_url"))
        case "vendor": return "Forwards to " + short(row.object("vendor_domain").text("forwarding"))
        case "blocked": return "Redirect not reaching visitors"
        case "pending": return "Redirect waiting for DNS"
        default: return "No redirect"
        }
    }

    static func rowSummary(_ row: WorkspaceDocument) -> String {
        [authLabel(row.text("auth_state")), trackingLabel(row), redirectLabel(row)].joined(separator: " · ")
    }

    static func short(_ url: String) -> String {
        var out = url
        for prefix in ["https://", "http://"] where out.hasPrefix(prefix) { out.removeFirst(prefix.count) }
        if out.hasSuffix("/") { out.removeLast() }
        return out
    }

    /// Why a typed tracking host cannot be used for `domain`, or nil.
    static func trackingHostProblem(_ raw: String, domain: String) -> String? {
        var host = raw.trimmedField.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        if host.isEmpty { return "Enter a tracking host." }
        if host.count > 253 || host.split(separator: ".").contains(where: { $0.count > 63 }) { return "Each part of a hostname is at most 63 characters, and the whole name at most 253." }
        let label = "[a-z0-9]([a-z0-9-]*[a-z0-9])?"
        if host.range(of: "^\(label)(\\.\(label))+$", options: .regularExpression) == nil { return "Use a plain hostname, like link.\(domain)." }
        if !host.hasSuffix("." + domain.lowercased()) { return "Use a subdomain of \(domain), like link.\(domain)." }
        return nil
    }

    /// Why a typed website cannot be the redirect's destination, or nil.
    static func redirectTargetProblem(_ raw: String, domain: String) -> String? {
        let text = raw.trimmedField
        if text.isEmpty { return "Enter the website to send visitors to." }
        guard let url = URL(string: text.contains("://") ? text : "https://" + text), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = url.host()?.lowercased(), host.contains(".")
        else { return "Enter a website address, like https://yourcompany.com." }
        if host == domain.lowercased() || host == "www." + domain.lowercased() { return "The redirect cannot point back at the same domain." }
        return nil
    }

    static let purposeLabel = ["ownership": "Ownership", "root": "Root", "www": "www", "website": "Website", "edge": "Edge"]
    static let reachLabel = ["ok": "Visitors get the redirect", "not_reaching": "Something else answers visitors",
                             "https_error": "HTTPS fails for visitors", "unreachable": "Nothing answered the check"]
    static let reachHint = [
        "not_routed": "A proxy in front of this instance does not route the domain to the tracking service yet.",
        "host_header": "The proxy rewrites the Host header. Pass the original host through to Warmbly.",
        "wrong_target": "DNS points somewhere other than this instance.",
        "certificate": "The certificate for the domain is missing or invalid.",
        "no_listener": "Nothing is listening on the address DNS points to.",
        "settling": "DNS changed recently. Check again in a few minutes.",
        "edge_record": "Cloudflare refused the domain because its A or AAAA records point at Cloudflare's own addresses.",
        "edge_inactive": "Cloudflare received the visit but has not activated the domain yet."
    ]
}

/// Whether Cloud can serve root redirects, read like web `cloudServing.ts`.
struct RedirectCloud: Equatable {
    /// A linked self-host's administrator (with a second factor) picks where redirects are served; everyone else keeps today's choice.
    var choosable = false
    var connected = false
    /// The link belongs to this workspace, not a legacy instance-wide connection.
    var workspaceLinked = false
    var available = false
    var limit = 0
    var used = 0
    /// The server said it is self-hosted, so a proxy in front of it is the member's own.
    var selfHosted = false

    var room: Int { max(0, limit - used) }
    /// Cloud would take one more redirect for this instance.
    var canServe: Bool { connected && workspaceLinked && available && used < limit }

    /// Cloud stays selectable for a redirect it already serves, but never once the link or the offer is gone.
    func open(current: String) -> Bool { canServe || (current == "cloud" && connected && available) }

    /// Where a new redirect goes when nobody picked: Cloud when it can, since it needs nothing on this server.
    var defaultServer: String { choosable && canServe ? "cloud" : "instance" }

    func cloudHint(current: String) -> String {
        if !available { return "Warmbly Cloud does not serve redirects for this instance right now." }
        if !open(current: current) && used >= limit { return "Warmbly Cloud serves up to \(limit) redirects for one instance, and this one has reached it." }
        if !open(current: current) { return "The Warmbly Cloud link is not tied to this workspace. Reconnect Warmbly Cloud from this workspace to serve redirects there." }
        return "Warmbly Cloud serves the redirect and its certificate, with nothing to set up on your server."
    }

    /// Admin bit for instance settings, mirroring `AdminPermManageSettings`.
    private static let adminManageSettings = 1 << 14

    /// Reads the link only on a self-host, for an instance administrator whose session presented a second factor.
    static func load(_ api: APIClient) async -> RedirectCloud {
        guard await StoreServer.selfHosted(api) == true else { return RedirectCloud() }
        let selfHost = RedirectCloud(selfHosted: true)
        guard let me: WorkspaceValue = try? await api.get("auth/me") else { return selfHost }
        let user = me.record
        guard (Int(user.text("admin_permissions")) ?? 0) & adminManageSettings == adminManageSettings,
              user.flag("session_mfa_verified"),
              let status: WorkspaceValue = try? await api.get("cloud-link") else { return selfHost }
        let root = status.record
        guard root.flag("connected") else { return selfHost }
        let offer = root.object("info").object("redirects")
        return RedirectCloud(choosable: true, connected: true, workspaceLinked: !root.object("link").text("organization_id").isEmpty,
                             available: offer.flag("available"), limit: offer.int("limit"), used: offer.int("used"), selfHosted: true)
    }
}

extension View {
    /// Loads the Cloud serving state for the open workspace, dropping an answer that arrives after a switch.
    func redirectCloud(_ cloud: Binding<RedirectCloud>, env: AppEnvironment) -> some View {
        task(id: env.session.currentOrgID) {
            cloud.wrappedValue = RedirectCloud()
            let org = env.session.currentOrgID
            let loaded = await RedirectCloud.load(env.api)
            guard org == env.session.currentOrgID, !Task.isCancelled else { return }
            cloud.wrappedValue = loaded
        }
    }
}

/// The calls the server gives longer than the client's default, as the web client times them.
enum DomainTimeout {
    /// Tracking suggestions probe DNS; vendor forwarding and vendor tracking call the vendor.
    static let vendor: TimeInterval = 60
    /// A bulk chunk runs vendor calls and a DNS probe per domain.
    static let bulk: TimeInterval = 180
}

// MARK: - One domain

struct SendingDomainDetail: View {
    @Environment(AppEnvironment.self) private var env
    let domain: String
    @State private var lastResult: (String, WorkspaceDocument)?
    @State private var cloud = RedirectCloud()

    var body: some View {
        let path = "emails/domains/\(domain)"
        let canEdit = env.session.canAct(.manageEmails)
        WorkspaceScreen(domain, .init("emails/domains")) { page, _ in
            if let row = page.rows.first(where: { $0.text("domain").caseInsensitiveCompare(domain) == .orderedSame }) {
                authSection(row)
                trackingSection(row, path: path, canEdit: canEdit)
                redirectSection(row, path: path, canEdit: canEdit)
                vendorSection(row, path: path, canEdit: canEdit)
                if let lastResult {
                    Section(lastResult.0) { WorkspaceBreakdown(record: lastResult.1) }
                }
            } else {
                Text("This domain is no longer used by any mailbox in this workspace.").foregroundStyle(.secondary)
            }
        }
        .redirectCloud($cloud, env: env)
    }

    private func authSection(_ row: WorkspaceDocument) -> some View {
        let state = row.text("auth_state")
        return Section {
            LabeledContent("Status") {
                Text(SendingDomain.authLabel(state))
                    .foregroundStyle(state == "passing" ? WTheme.positive : state == "failing" ? WTheme.negative : WTheme.inkSecondary)
            }
            ForEach([("SPF", "auth_spf"), ("DKIM", "auth_dkim"), ("DMARC", "auth_dmarc")], id: \.0) { name, key in
                LabeledContent(name, value: state == "unknown" || state.isEmpty ? "Not checked" : row.flag(key) ? "Found" : "Not found")
            }
            LabeledContent("Mailboxes", value: "\(row.int("mailboxes"))")
            if !row.strings("mail_hosts").isEmpty { LabeledContent("Mail hosts", value: row.strings("mail_hosts").joined(separator: ", ")) }
        } header: {
            Text("Authentication")
        } footer: {
            Text("Records are read from public DNS. Change them at the domain's DNS provider.")
        }
    }

    @ViewBuilder private func trackingSection(_ row: WorkspaceDocument, path: String, canEdit: Bool) -> some View {
        Section {
            LabeledContent("Links and opens", value: SendingDomain.trackingLabel(row))
            ForEach(Array(row.rows("tracking_domains").enumerated()), id: \.offset) { _, host in
                WorkspaceRow(host.text("host"), "\(host.int("mailboxes")) mailboxes", symbol: "link",
                             color: host.flag("verified") ? WTheme.positive : WTheme.warning,
                             value: host.flag("verified") ? "Verified" : "Waiting for DNS")
            }
            if canEdit && !SendingDomain.noDNSControl(domain) {
                NavigationLink(row.rows("tracking_domains").isEmpty ? "Set a tracking host" : "Change tracking host") {
                    DomainTracking(domain: domain, path: path, hasHost: !row.rows("tracking_domains").isEmpty) { lastResult = ("Tracking host", $0) }
                }
            }
        } header: {
            Text("Tracking")
        } footer: {
            Text(SendingDomain.noDNSControl(domain) ? "Nobody can add DNS records to this domain, so its mailboxes use the shared tracking host."
                : "A host on your own domain keeps tracked links from pointing at a domain other senders share.")
        }
    }

    @ViewBuilder private func redirectSection(_ row: WorkspaceDocument, path: String, canEdit: Bool) -> some View {
        let redirect = row.object("redirect")
        Section {
            LabeledContent("Status", value: SendingDomain.redirectLabel(row))
            if !redirect.isEmpty {
                LabeledContent("Destination", value: redirect.text("target_url"))
                LabeledContent("Includes www", value: redirect.flag("include_www") ? "Yes" : "No")
                LabeledContent("Served by", value: redirect.text("served_by") == "cloud" ? "Warmbly Cloud" : "This instance")
                if redirect["target_active"] == .bool(false) {
                    Text(redirect.text("target_inactive_reason", "The destination is not on one of this workspace's domains, so visitors get the domain's default page."))
                        .font(.subheadline).foregroundStyle(WTheme.warning)
                }
                websiteProof(redirect.object("website"))
                let reach = redirect.object("reach")
                if !reach.isEmpty {
                    LabeledContent("Visitor check", value: SendingDomain.reachLabel[reach.text("status")] ?? reach.text("status").workspaceLabel)
                    if let hint = SendingDomain.reachHint[reach.text("hint")] { Text(hint).font(.subheadline).foregroundStyle(WTheme.inkSecondary) }
                    if !reach.text("detail").isEmpty { Text(reach.text("detail")).font(.subheadline).foregroundStyle(WTheme.inkSecondary) }
                    if !reach.text("proxy").isEmpty { LabeledContent("Answered by", value: reach.text("proxy")) }
                }
                if !redirect.text("last_checked_at").isEmpty { LabeledContent("Last checked", value: Placement.date(redirect.text("last_checked_at"))) }
                if !redirect.text("last_error").isEmpty { Text(redirect.text("last_error")).font(.subheadline).foregroundStyle(WTheme.negative) }
            }
            if canEdit && !SendingDomain.noDNSControl(domain) {
                NavigationLink(redirect.isEmpty ? "Add a redirect" : "Change the redirect") {
                    DomainRedirectEditor(domain: domain, path: path, row: redirect, cloud: cloud) { lastResult = ("Redirect saved", $0) }
                }
                // Cloudflare refusing the records is fixed in DNS, not by moving servers, as on the web.
                if SendingDomain.redirectBlocked(redirect) && redirect.text("served_by") != "cloud" && cloud.choosable && cloud.canServe
                    && !["edge_record", "edge_inactive"].contains(redirect.object("reach").text("hint")) {
                    WorkspaceButton("Serve it from Warmbly Cloud", symbol: "cloud",
                                    confirmation: "Serve the redirect for \(domain) from Warmbly Cloud? Its root records change, so it pauses until the new records shown afterwards are in place.") {
                        let fields: WorkspaceDocument = ["target_url": redirect["target_url"] ?? .string(""),
                                                         "include_www": .bool(redirect.flag("include_www")), "served_by": .string("cloud")]
                        lastResult = ("Redirect moved", try await env.api.change(.put, "\(path)/redirect", fields).record)
                    }
                }
                if !redirect.isEmpty {
                    WorkspaceButton("Check DNS now", symbol: "arrow.clockwise") {
                        lastResult = ("DNS check", try await env.api.change(.post, "\(path)/redirect/verify").record)
                    }
                    WorkspaceButton("Remove redirect", symbol: "trash", destructive: true,
                                    confirmation: "Stop redirecting \(domain)? Visitors get the domain's default page. Remove the old records at your DNS provider too.") {
                        try await env.api.change(.delete, "\(path)/redirect")
                        lastResult = nil
                    }
                }
            }
        } header: {
            Text("Website redirect")
        } footer: {
            Text("Sends visitors who open \(domain) in a browser to your website. Warmbly also checks DNS every 10 minutes.")
        }
        let records = redirect.rows("records")
        if !records.isEmpty {
            Section {
                ForEach(Array(records.enumerated()), id: \.offset) { _, record in DomainDNSRecordRow(record: record) }
            } header: {
                Text("DNS records to add")
            } footer: {
                Text("Add these at the domain's DNS provider, then check DNS.")
            }
        }
        if SendingDomain.redirectBlocked(redirect) && redirect["target_active"] != .bool(false) {
            RedirectTroubleshoot(domain: domain, redirect: redirect, selfHosted: cloud.selfHosted)
        }
    }

    @ViewBuilder private func websiteProof(_ website: WorkspaceDocument) -> some View {
        let record = website.object("record")
        if !record.isEmpty && !website.flag("verified") {
            Text("Add this TXT record at \(website.text("domain"))'s DNS to confirm the website is this workspace's.")
                .font(.subheadline).foregroundStyle(WTheme.warning)
            DomainDNSRecordRow(record: record)
        }
    }

    @ViewBuilder private func vendorSection(_ row: WorkspaceDocument, path: String, canEdit: Bool) -> some View {
        let vendor = row.object("vendor_domain")
        let name = SendingDomain.vendor(row)
        if !name.isEmpty {
            Section {
                LabeledContent("Vendor", value: name.workspaceLabel)
                if vendor.isEmpty {
                    Text("Mailboxes on this domain were imported from this vendor, but no connected vendor account holds the domain.")
                        .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                } else {
                    LabeledContent("Forwards root to", value: vendor.text("forwarding", "Nowhere"))
                    if vendor.flag("forwarding_reviewed") {
                        Text("The vendor's staff apply forwarding changes by hand, so a change can take a while to show.")
                            .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    }
                    LabeledContent("Can add DNS records", value: SendingDomain.vendorCanCNAME(vendor) ? "Yes" : "No")
                    if canEdit && vendor.flag("can_forward") {
                        NavigationLink(vendor.text("forwarding").isEmpty ? "Forward at the vendor" : "Change vendor forwarding") {
                            VendorForwardingEditor(domain: domain, path: path, vendor: name.workspaceLabel,
                                                   current: vendor.text("forwarding")) { lastResult = ("Vendor forwarding", $0) }
                        }
                    }
                    if canEdit && vendor.flag("can_unforward") && !vendor.text("forwarding").isEmpty {
                        WorkspaceButton("Stop vendor forwarding", symbol: "xmark.circle", destructive: true,
                                        confirmation: "Ask \(name.workspaceLabel) to stop forwarding \(domain)?") {
                            lastResult = ("Vendor forwarding", try await env.api.change(.put, "\(path)/vendor-forwarding", ["url": .string("")],
                                                                                        timeout: DomainTimeout.vendor).record)
                        }
                    }
                }
            } header: {
                Text("Inbox vendor")
            }
        }
    }
}

struct DomainDNSRecordRow: View {
    let record: WorkspaceDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(SendingDomain.purposeLabel[record.text("purpose")] ?? record.text("purpose").workspaceLabel) · \(record.text("type"))")
                    .font(.subheadline.weight(.medium))
                if record.flag("optional") { Text("Optional").font(.caption).foregroundStyle(WTheme.accentDeep) }
                Spacer()
                if record["ok"] != nil {
                    Label(record.flag("ok") ? "In place" : "Missing", systemImage: record.flag("ok") ? "checkmark.circle.fill" : "circle.dashed")
                        .font(.caption).foregroundStyle(record.flag("ok") ? WTheme.positive : WTheme.warning)
                }
            }
            copyLine("Name", record.text("name"))
            copyLine("Value", record.text("value"))
        }
        .padding(.vertical, 4)
    }

    private func copyLine(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.caption).foregroundStyle(WTheme.inkSecondary).frame(width: 44, alignment: .leading)
            Text(value).font(.footnote.monospaced()).textSelection(.enabled)
            Spacer()
            Button("Copy \(title.lowercased())", systemImage: "doc.on.doc") { UIPasteboard.general.string = value }
                .labelStyle(.iconOnly).buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
        }
    }
}

// MARK: - Tracking host

private struct DomainTracking: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let domain: String
    let path: String
    let hasHost: Bool
    let applied: (WorkspaceDocument) -> Void
    @State private var host = ""
    @State private var byVendor = false
    /// The suggestion probes DNS (and the vendor), so it is read with the longer timeout the server allows.
    @State private var suggestion: WorkspaceDocument?
    @State private var suggestionIssue: String?

    var body: some View {
        Form {
            let suggestion = suggestion ?? [:]
            let vendor = suggestion.object("vendor_domain")
            let problem = SendingDomain.trackingHostProblem(host, domain: domain)
            Section {
                if self.suggestion == nil && suggestionIssue == nil {
                    HStack { Text("Checking DNS…").foregroundStyle(WTheme.inkSecondary); Spacer(); ProgressView() }
                } else if let suggestionIssue {
                    Text(suggestionIssue).font(.subheadline).foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await loadSuggestion() } }
                } else {
                    LabeledContent("Suggested host", value: suggestion.text("host"))
                    LabeledContent("Status", value: suggestionLabel(suggestion.text("status")))
                    if suggestion.text("status") == "suggested" {
                        DomainDNSRecordRow(record: ["type": .string("CNAME"), "purpose": .string("tracking"),
                                                    "name": suggestion["host"] ?? .string(""), "value": suggestion["cname_target"] ?? .string("")])
                    }
                    Button("Use this host") { host = suggestion.text("host") }.disabled(host == suggestion.text("host"))
                }
            } header: {
                Text("Suggestion")
            } footer: {
                Text("A host saved before its CNAME exists switches on by itself once DNS resolves.")
            }
            Section {
                TextField("link.\(domain)", text: $host)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                if !host.isEmpty, let problem { Text(problem).font(.subheadline).foregroundStyle(WTheme.warning) }
                if SendingDomain.vendorCanCNAME(vendor) {
                    Toggle("Have \(vendor.text("vendor").workspaceLabel) add the CNAME", isOn: $byVendor)
                }
                WorkspaceButton("Use for every mailbox on \(domain)", symbol: "checkmark.circle",
                                confirmation: byVendor ? "Ask the vendor to add the CNAME, then use \(host.trimmedField) for every mailbox on \(domain)?"
                                    : "Use \(host.trimmedField) for links and opens on every mailbox on \(domain)?") {
                    let fields: WorkspaceDocument = ["host": .string(host.trimmedField.lowercased())]
                    let result = byVendor ? try await env.api.change(.post, "\(path)/vendor-tracking", fields, timeout: DomainTimeout.vendor)
                        : try await env.api.change(.put, "\(path)/tracking", fields)
                    applied(result.record)
                    dismiss()
                }
                .disabled(problem != nil)
            } header: {
                Text("Tracking host")
            }
            if hasHost {
                Section {
                    WorkspaceButton("Go back to the shared host", symbol: "arrow.uturn.backward", destructive: true,
                                    confirmation: "Stop using a custom tracking host on \(domain)'s mailboxes? Links already sent keep working.") {
                        applied(try await env.api.change(.put, "\(path)/tracking", ["host": .string("")]).record)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle("Tracking host")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: env.session.currentOrgID) { await loadSuggestion() }
        .refreshable { await loadSuggestion() }
        .onChange(of: SendingDomain.vendorCanCNAME((suggestion ?? [:]).object("vendor_domain"))) { _, can in if !can { byVendor = false } }
        .storeWorkspaceBound()
    }

    private func loadSuggestion() async {
        let org = env.session.currentOrgID
        suggestionIssue = nil
        do {
            let value: WorkspaceValue = try await env.api.request(.get, "\(path)/tracking-suggestion", timeout: DomainTimeout.vendor)
            guard org == env.session.currentOrgID else { return }
            suggestion = value.record
        } catch is CancellationError {
            return
        } catch {
            guard org == env.session.currentOrgID else { return }
            suggestionIssue = error.localizedDescription
        }
    }

    private func suggestionLabel(_ status: String) -> String {
        switch status {
        case "active": "Already in use and verified"
        case "found": "DNS already points here"
        default: "Needs its CNAME record"
        }
    }
}

// MARK: - Redirect

private struct DomainRedirectEditor: View {
    @Environment(AppEnvironment.self) private var env
    let domain: String
    let path: String
    let saved: (WorkspaceDocument) -> Void
    let cloud: RedirectCloud
    /// Where the redirect is served today; empty for a new one.
    let current: String
    @State private var data: WorkspaceDocument
    @State private var proof: WorkspaceDocument?
    /// The member's pick; nil keeps today's server, or the default for a new redirect.
    @State private var servedPick: String?

    init(domain: String, path: String, row: WorkspaceDocument, cloud: RedirectCloud, saved: @escaping (WorkspaceDocument) -> Void) {
        self.domain = domain
        self.path = path
        self.saved = saved
        self.cloud = cloud
        current = row.isEmpty ? "" : row.text("served_by", "instance")
        _data = State(initialValue: row.isEmpty ? ["target_url": .string(""), "include_www": .bool(true)] : row.only(["target_url", "include_www"]))
    }

    /// Where saving serves it from; a Cloud pick that Cloud can no longer take falls back to this server.
    private var server: String {
        let pick = servedPick ?? (current.isEmpty ? cloud.defaultServer : current)
        return pick == "cloud" && !cloud.open(current: current) && current != "cloud" ? "instance" : pick
    }

    private var moving: Bool { !current.isEmpty && server != current }

    private var confirmation: String {
        var text = "Redirect visitors of \(domain) to \(data.text("target_url").trimmedField)"
        if cloud.choosable { text += server == "cloud" ? " from Warmbly Cloud" : " from this server" }
        text += "?"
        if moving { text += " Its root records change, so it pauses until the new records are in place." }
        return text + " Add the DNS records shown afterwards."
    }

    var body: some View {
        let problem = SendingDomain.redirectTargetProblem(data.text("target_url"), domain: domain)
        WorkspaceEditor("Website redirect", valid: problem == nil, confirmation: confirmation) {
            var request = data
            let target = data.text("target_url").trimmedField
            request["target_url"] = .string(target.contains("://") ? target : "https://" + target)
            // Only a linked self-host's administrator chooses; otherwise the field is left out and the server keeps today's choice.
            if cloud.choosable { request["served_by"] = .string(server) }
            do {
                saved(try await env.api.change(.put, "\(path)/redirect", request).record)
            } catch let error as APIError where error.code == "redirect_target_not_own_domain" {
                // Not refused for good: the website only has to carry the workspace's TXT record.
                let website = try await env.api.change(.post, "\(path)/redirect/website", ["target_url": request["target_url"] ?? .string("")]).record
                guard website.flag("verified") else {
                    proof = website
                    throw WorkspaceIssue("Add the TXT record shown for \(website.text("domain")) to confirm the website is yours, then save again.")
                }
                saved(try await env.api.change(.put, "\(path)/redirect", request).record)
            }
        } content: {
            Section {
                WorkspaceFields(data: $data, fields: [.init("target_url", "Website", .url, required: true)])
                if !data.text("target_url").isEmpty, let problem { Text(problem).font(.subheadline).foregroundStyle(WTheme.warning) }
                Toggle("Also redirect www.\(domain)", isOn: $data.flag("include_www"))
            } footer: {
                Text("Usually your main website. If you do not send from its domain, Warmbly asks for one TXT record there once, to confirm the website is yours.")
            }
            if cloud.choosable {
                Section {
                    Picker("Served from", selection: Binding(get: { server }, set: { servedPick = $0 })) {
                        Text("This server").tag("instance")
                        if cloud.open(current: current) || current == "cloud" { Text("Warmbly Cloud").tag("cloud") }
                    }
                } header: {
                    Text("Served from")
                } footer: {
                    Text(server == "cloud" ? cloud.cloudHint(current: current)
                        : "Point the domain at this instance. If a proxy sits in front of Warmbly, it has to send the domain on."
                            + (cloud.open(current: current) ? "" : " " + cloud.cloudHint(current: current)))
                }
            }
            if let proof, !proof.object("record").isEmpty {
                Section("Confirm the website") { DomainDNSRecordRow(record: proof.object("record")) }
            }
        }
        .onChange(of: data.text("target_url")) { proof = nil }
    }
}

// MARK: - Vendor forwarding

/// Asks the vendor holding the domain to forward its root; the vendor call can take up to a minute.
private struct VendorForwardingEditor: View {
    @Environment(AppEnvironment.self) private var env
    let domain: String
    let path: String
    let vendor: String
    let saved: (WorkspaceDocument) -> Void
    @State private var data: WorkspaceDocument

    init(domain: String, path: String, vendor: String, current: String, saved: @escaping (WorkspaceDocument) -> Void) {
        self.domain = domain
        self.path = path
        self.vendor = vendor
        self.saved = saved
        _data = State(initialValue: ["url": .string(current)])
    }

    var body: some View {
        let problem = SendingDomain.redirectTargetProblem(data.text("url"), domain: domain)
        WorkspaceEditor("Vendor forwarding", valid: problem == nil,
                        confirmation: "Ask \(vendor) to forward \(domain) to \(data.text("url").trimmedField)?") {
            let target = data.text("url").trimmedField
            let fields: WorkspaceDocument = ["url": .string(target.contains("://") ? target : "https://" + target)]
            saved(try await env.api.change(.put, "\(path)/vendor-forwarding", fields, timeout: DomainTimeout.vendor).record)
        } content: {
            Section {
                WorkspaceFields(data: $data, fields: [.init("url", "Website", .url, required: true)])
                if !data.text("url").isEmpty, let problem { Text(problem).font(.subheadline).foregroundStyle(WTheme.warning) }
            } footer: {
                Text("\(vendor) forwards visitors who open \(domain) to this website. Asking can take up to a minute.")
            }
        }
    }
}

// MARK: - Warmup routing

/// Premium-pool routing preferences: weight multiplies the draw, 0 excludes; needs MANAGE_SETTINGS, PATCH replaces the whole rule.
struct WarmupRoutingView: View {
    @Environment(AppEnvironment.self) private var env
    private let path = "warmup/routing"

    var body: some View {
        WorkspaceScreen("Warmup routing", .init(path, key: "rules")) { page, _ in
            Section {
                NavigationLink { WarmupRoutingEditor(rule: nil, path: path) } label: {
                    WorkspaceRow("New rule", symbol: "plus")
                }
            } footer: {
                Text("Rules shape which partners paid-pool warmup prefers. The first enabled rule that matches a pair, lowest priority number first, sets its weight: above 1 prefers the pair, below 1 avoids it, 0 never pairs them.")
            }
            Section {
                WorkspaceRows(page.rows, empty: "No routing rules. Partners are chosen normally.") { rule in
                    NavigationLink { WarmupRoutingEditor(rule: rule, path: "\(path)/\(rule.recordID)") } label: {
                        WorkspaceRow(rule.text("name"), WarmupRouting.summary(rule), symbol: "arrow.triangle.branch",
                                     color: rule.flag("enabled") ? WTheme.accentDeep : WTheme.inkSecondary,
                                     value: rule.flag("enabled") ? "×" + rule.text("weight", "0") : "Off")
                    }
                }
            }
        }
    }
}

enum WarmupRouting {
    static let types = [("any", "Any"), ("domain", "Domain"), ("tld", "Top-level domain"), ("provider", "Provider")]
    static let providers = ["google", "microsoft", "yahoo", "apple", "proton", "zoho", "custom"]

    static func side(_ type: String, _ value: String) -> String {
        switch type {
        case "domain": "@" + value
        case "tld": "." + value
        case "provider": value.workspaceLabel
        default: "anyone"
        }
    }

    static func summary(_ rule: WorkspaceDocument) -> String {
        "From " + side(rule.text("sender_match_type"), rule.text("sender_match_value"))
            + " to " + side(rule.text("recipient_match_type"), rule.text("recipient_match_value"))
            + " · priority \(rule.int("priority"))"
    }
}

private struct WarmupRoutingEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let rule: WorkspaceDocument?
    let path: String
    @State private var data: WorkspaceDocument

    init(rule: WorkspaceDocument?, path: String) {
        self.rule = rule
        self.path = path
        let defaults: WorkspaceDocument = ["name": .string(""), "priority": .integer(0), "sender_match_type": .string("any"),
                                           "sender_match_value": .string(""), "recipient_match_type": .string("any"),
                                           "recipient_match_value": .string(""), "weight": .integer(1), "enabled": .bool(true)]
        _data = State(initialValue: defaults.merging(rule?.only(Array(defaults.keys)) ?? [:]) { $1 })
    }

    private var problem: String? {
        if data.text("name").trimmedField.isEmpty { return "Name the rule." }
        for side in ["sender", "recipient"] where data.text("\(side)_match_type") != "any" && data.text("\(side)_match_value").trimmedField.isEmpty {
            return "Enter the \(side) value to match."
        }
        if (Double(data.text("weight")) ?? -1) < 0 { return "Weight is 0 or more." }
        return nil
    }

    var body: some View {
        WorkspaceEditor(rule == nil ? "New rule" : "Routing rule", valid: problem == nil) {
            var request = data
            request["name"] = .string(data.text("name").trimmedField)
            if rule == nil { try await env.api.change(.post, path, request) } else { try await env.api.change(.patch, path, request) }
        } content: {
            Section {
                WorkspaceFields(data: $data, fields: [.init("name", "Name", required: true)])
                Toggle("Enabled", isOn: $data.flag("enabled"))
                WorkspaceFields(data: $data, fields: [.init("priority", "Priority", .number), .init("weight", "Weight", .decimal)])
            } footer: {
                Text(problem ?? "Lower priority numbers are checked first and the first match decides. Weight 0 means these senders never write to these recipients.")
            }
            matchSection("Sender", "sender")
            matchSection("Recipient", "recipient")
            if rule != nil {
                Section {
                    WorkspaceButton("Delete rule", symbol: "trash", destructive: true, confirmation: "Delete “\(data.text("name"))”? Partner selection stops using it.") {
                        try await env.api.change(.delete, path)
                        dismiss()
                    }
                }
            }
        }
    }

    @ViewBuilder private func matchSection(_ title: String, _ side: String) -> some View {
        let typeKey = "\(side)_match_type"
        let valueKey = "\(side)_match_value"
        Section(title) {
            Picker("Match by", selection: $data.string(typeKey)) {
                ForEach(WarmupRouting.types, id: \.0) { Text($0.1).tag($0.0) }
            }
            .onChange(of: data.text(typeKey)) { data[valueKey] = .string("") }
            switch data.text(typeKey) {
            case "provider":
                Picker("Provider", selection: $data.string(valueKey)) {
                    Text("Choose").tag("")
                    ForEach(WarmupRouting.providers, id: \.self) { Text($0 == "custom" ? "Own domain" : $0.workspaceLabel).tag($0) }
                }
            case "domain":
                TextField("example.com", text: $data.string(valueKey)).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            case "tld":
                TextField("com", text: $data.string(valueKey)).textInputAutocapitalization(.never).autocorrectionDisabled()
            default:
                EmptyView()
            }
        }
    }
}
